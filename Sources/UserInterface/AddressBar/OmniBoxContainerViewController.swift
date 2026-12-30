// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import QuartzCore

extension Notification.Name {
    /// Posted by the blocking overlays (omnibox, tab search) when they show
    /// or hide — object is the browser window, userInfo carries
    /// `visible: Bool` and `surface: "omnibox" | "tabSearch"`. The peek and
    /// reader panels listen: the omnibox draws above them, so they only go
    /// input-inert beneath it; tab search they must fully step aside for.
    static let phiInWindowOverlayVisibilityChanged =
        Notification.Name("PhiInWindowOverlayVisibilityChanged")
}

/// Full-screen root for the omnibox overlay. Outside the omnibox panel it dismisses the overlay
/// and forwards the click to views below so controls (e.g. buttons) still activate.
private final class OmniBoxContainerRootView: NSView {
    weak var controller: OmniBoxContainerViewController?

    // Unhandled scrolling inside the box must not reach the sidebar or page behind it.
    override func scrollWheel(with event: NSEvent) {}

    override func mouseDown(with event: NSEvent) {
        guard let controller else {
            super.mouseDown(with: event)
            return
        }
        controller.handleBackgroundMouseDown(event)
    }
}

final class OmniBoxContainerViewController: NSViewController {
    /// Closes the omnibox and nothing else, whatever it is bound to.
    private static let dismissalKey = ShortcutsKey(characters: "w", modifiers: .command)

    /// Whether the omnibox handles `key` itself, so that no command bound to it
    /// runs while the omnibox is open.
    static func reserves(_ key: ShortcutsKey) -> Bool {
        key == dismissalKey || key.characters == "\u{1b}"
            || key.modifiers.contains(.command) && ["\r", "\u{3}"].contains(key.characters)
    }

    private(set) var omniBoxController: OmniBoxViewController?
    private var cancellables = Set<AnyCancellable>()
    
    private let omniBoxWidth: CGFloat = 520
    /// Input row + max suggestions + 1 (separator).
    static var maxOmniBoxHeight: CGFloat {
        OmniBoxViewController.inputHeight + OmniBoxViewController.maxSuggestionHeight + 1
    }
    private var maxOmniBoxHeight: CGFloat { Self.maxOmniBoxHeight }
    private let collapsedOmniBoxHeight: CGFloat = 52 // base 52 + separator 1
    private let centeredHorizontalInset: CGFloat
    /// Whether the omnibox floats in its own window rather than over its
    /// host Browser's window: it then centers without the host's sidebar,
    /// ignores the host's tab changes, and is no in-window overlay of the
    /// host (which would otherwise eclipse its panels and take key back on
    /// hide).
    private let isDetachedFromHostWindow: Bool
    /// Overrides the box's natural width when it is not anchored to an
    /// address bar.
    private let fixedBoxWidth: CGFloat?
    private weak var parentView: EventBlockBgView?
    private var showFromAddressBar: Bool = false
    private weak var addressView: NSView?
    private(set) var hasShown = false
    private var needsShowAnimation = false
    private var animationOn = false
    private var presentationGeneration: UInt64 = 0
    private weak var browserState: BrowserState?
    private var focusingTabObserver: AnyCancellable?
    private var keyboardMonitor: Any?
    private weak var escapeDismissalPanel: NSWindow?
    private weak var escapeDismissalWindow: NSWindow?
    /// The open session whose submission is handed off rather than opened
    /// here (`handOffNextSubmission`). Ends with the omnibox's next hide.
    private var submissionHandoff: SubmissionHandoff?

    private struct SubmissionHandoff {
        let onSubmit: (String) -> Void
        let onDismissWithoutSubmission: () -> Void
        var submittedURL: String?
    }

    /// Whether the omnibox currently up hands its submission off.
    var isHandingOffSubmission: Bool { submissionHandoff != nil }

    var isAnchoredToAddressBarForTesting: Bool {
        showFromAddressBar && addressView != nil
    }
    
    init(
        browserState: BrowserState,
        superView: EventBlockBgView? = nil,
        centeredHorizontalInset: CGFloat = 0,
        isDetachedFromHostWindow: Bool = false,
        fixedBoxWidth: CGFloat? = nil
    ) {
        self.centeredHorizontalInset = max(centeredHorizontalInset, 0)
        self.isDetachedFromHostWindow = isDetachedFromHostWindow
        self.fixedBoxWidth = fixedBoxWidth
        super.init(nibName: nil, bundle: nil)
        self.browserState = browserState
        self.parentView = superView
        omniBoxController = OmniBoxViewController(
            viewModel: .init(windowState: browserState, enableUnifiedOmnibox: UnifiedOmnibox.isEnabled),
            state: browserState)
        omniBoxController?.setActionDelegate(self)
        
        superView?.mouseDown = { [weak self] event in
            self?.handleBackgroundMouseDown(event)
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func loadView() {
        let root = OmniBoxContainerRootView()
        root.controller = self
        view = root
        view.wantsLayer = true
        view.postsFrameChangedNotifications = true
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        setupOmniBoxView()
        setupSuggestionObserver()
        setupFrameObserver()
        setupKeyboardMonitoring()
        view.window?.makeFirstResponder(omniBoxController?.view)
    }
    
    override func viewWillDisappear() {
        super.viewWillDisappear()
        showFromAddressBar = false
        addressView = nil
        hasShown = false
    }
    
    private func setupOmniBoxView() {
        guard let omniBoxView = omniBoxController?.view else { return }
        
        omniBoxView.wantsLayer = true
        omniBoxView.translatesAutoresizingMaskIntoConstraints = true
        omniBoxView.autoresizingMask = []
        view.addSubview(omniBoxView)
    }
    
    private func setupFrameObserver() {
    }
    
    private func setupKeyboardMonitoring() {
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyboardEvent(event)
        }
    }

    func handleKeyboardEvent(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53, let dismissalWindow = escapeDismissalWindow {
            let belongsToDismissalWindow = event.window === escapeDismissalPanel
                || event.window === dismissalWindow
                || event.window?.parent === dismissalWindow
            if event.type == .keyUp {
                escapeDismissalPanel = nil
                escapeDismissalWindow = nil
                return belongsToDismissalWindow ? nil : event
            }
            // Keep the rest of the held Escape press out of the restored responder chain.
            if event.type == .keyDown, event.isARepeat, belongsToDismissalWindow {
                return nil
            }
            escapeDismissalPanel = nil
            escapeDismissalWindow = nil
        }
        guard event.type == .keyDown, hasShown,
              let window = view.window, event.window === window else { return event }
        if omniBoxController?.handleKeywordSearchSpaceKeyDown(event) == true {
            return nil
        }
        return handleKeyDown(event: event)
    }
    
    private func observeFocusingTabChange() {
        guard !isDetachedFromHostWindow else { return }
        focusingTabObserver = browserState?.$focusingTab
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.hideOmniBox()
            }
    }
    
    fileprivate func handleBackgroundMouseDown(_ event: NSEvent) {
        guard let omniBoxView = omniBoxController?.view else { return }

        let clickPointInRoot = view.convert(event.locationInWindow, from: nil)
        let omniBoxFrameInRoot = omniBoxView.frame
        guard !omniBoxFrameInRoot.contains(clickPointInRoot) else { return }

        let locationInWindow = event.locationInWindow
        guard let window = event.window else {
            hideOmniBox()
            return
        }

        hideOmniBox()

        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            Self.forwardFirstClickToUnderlyingContent(
                at: locationInWindow,
                in: window,
                originalEvent: event
            )
        }
    }

    /// After the overlay is removed from the window, replay the click so AppKit performs
    /// normal hit testing and tracking (native buttons, embedded views, etc.).
    /// `NSControl.performClick` and direct `mouseDown`/`mouseUp` on a pre-hit-tested view are
    /// unreliable here (e.g. async delivery vs `currentEvent` / control tracking). The pair is
    /// posted to the event queue rather than sent straight to the window: a control that
    /// tracks a press pulls its release from the queue, and only a queued release — with the
    /// target window's own coordinates — ends that tracking as a click. The physical release
    /// of the original click goes to the overlay's panel and means nothing to the target.
    private static func forwardFirstClickToUnderlyingContent(
        at locationInWindow: NSPoint,
        in window: NSWindow,
        originalEvent: NSEvent
    ) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let windowNumber = window.windowNumber
        let flags = originalEvent.modifierFlags
        let clickCount = originalEvent.clickCount
        let eventNumber = originalEvent.eventNumber
        let pressureDown = originalEvent.pressure

        guard let mouseDown = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: locationInWindow,
            modifierFlags: flags,
            timestamp: timestamp,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: pressureDown
        ) else { return }

        guard let mouseUp = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: locationInWindow,
            modifierFlags: flags,
            timestamp: timestamp + 0.02,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: 0.0
        ) else { return }

        NSApp.postEvent(mouseDown, atStart: false)
        NSApp.postEvent(mouseUp, atStart: false)
    }
    
    
    func showOmniBox(fromAddressBar: Bool, addressView: NSView? = nil) {
        presentationGeneration += 1
        omniBoxController?.prepareForPresentation()
        self.addressView = addressView
        showFromAddressBar = fromAddressBar && addressView != nil
        needsShowAnimation = true
        omniBoxController?.logOpenTrace(
            stage: "show-omnibox",
            details: "fromAddressBar=\(fromAddressBar) anchored=\(showFromAddressBar)"
        )
        if !showFromAddressBar {
            // Reposition on every opening, even when the content size is unchanged.
            updateOmniBoxFrame()
            omniBoxController?.view.alphaValue = shownAlpha
            hasShown = true
        } else {
            showOmniboxReletiveToAdressView(omniBoxController?.contentSize ?? .zero)
        }
        reclaimKeyFromChildWindow()
        omniBoxController?.focusTextField()
        observeFocusingTabChange()
        postInWindowOverlayVisibility(true)
    }

    /// A shortcut pressed while a child window of this window holds key (the
    /// sidebar folder preview, the find bar) never reaches this window's
    /// `sendEvent`, which is where an explicit interaction reclaims key, and
    /// `ShellWindow` refuses first-responder changes while a child is key.
    /// Opening the omnibox is such an interaction, so it takes key back here.
    /// Key held by another top-level window is left alone.
    private func reclaimKeyFromChildWindow() {
        guard let window = view.window, let keyWindow = NSApp.keyWindow, keyWindow !== window else { return }
        var ancestor = keyWindow.parent
        while let current = ancestor {
            if current === window {
                window.makeKey()
                return
            }
            ancestor = current.parent
        }
    }

    private func postInWindowOverlayVisibility(_ visible: Bool) {
        guard !isDetachedFromHostWindow else { return }
        NotificationCenter.default.post(name: .phiInWindowOverlayVisibilityChanged,
                                        object: view.window?.parent ?? view.window,
                                        userInfo: ["visible": visible, "surface": "omnibox",
                                                   "windowId": browserState?.windowId as Any])
    }

    /// Turns an omnibox that is already up into the centered pane picker of
    /// `BrowserState.pendingSplitPreview`, as a fresh open would present it.
    /// Bypasses `hideOmniBox`, which would end the preview.
    func representAsSplitPanePicker() {
        omniBoxController?.reset()
        showOmniBox(fromAddressBar: false)
    }

    /// Makes the omnibox session that is up (or about to open) a URL picker:
    /// its submission is not opened in this window but handed to `onSubmit`
    /// as a destination URL once the omnibox hides. Any other way the
    /// omnibox goes away — Escape, a click outside, Cmd+W, a focus change, a
    /// toggle — calls `onDismissWithoutSubmission` instead. Exactly one of
    /// the two runs, after which the omnibox opens normally again.
    func handOffNextSubmission(
        onSubmit: @escaping (String) -> Void,
        onDismissWithoutSubmission: @escaping () -> Void
    ) {
        finishSubmissionHandoff()
        submissionHandoff = SubmissionHandoff(
            onSubmit: onSubmit,
            onDismissWithoutSubmission: onDismissWithoutSubmission
        )
        omniBoxController?.setSubmissionURLHandler { [weak self] url in
            self?.submissionHandoff?.submittedURL = url
        }
    }

    private func finishSubmissionHandoff() {
        guard let handoff = submissionHandoff else { return }
        submissionHandoff = nil
        omniBoxController?.setSubmissionURLHandler(nil)
        if let url = handoff.submittedURL {
            handoff.onSubmit(url)
        } else {
            handoff.onDismissWithoutSubmission()
        }
    }

    func hideOmniBox(fromAddressBar: Bool = false) {
        presentationGeneration += 1
        let generation = presentationGeneration
        omniBoxController?.endV2Presentation()
        // At hide START, not completion: the overlay is on its way out, and
        // anything that deferred to it may take key back behind the fade.
        postInWindowOverlayVisibility(false)
        defer { finishSubmissionHandoff() }
        focusingTabObserver = nil
        browserState?.endSplitPreview()
        guard animationOn else {
           hideOmniBoxWithoutAnimation()
            return
        }
        
        if self.showFromAddressBar {
            hideOmniBoxFromAddressbarWithAnimation()
        } else {
            guard let omniBoxView = omniBoxController?.view else { return }
            let duration: TimeInterval = 0.33
            
            let fadeAnimation = CABasicAnimation(keyPath: "opacity")
            fadeAnimation.fromValue = 1.0
            fadeAnimation.toValue = 0.0
            fadeAnimation.duration = duration
            fadeAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            
            let scaleAnimation = CABasicAnimation(keyPath: "transform")
            scaleAnimation.fromValue = CATransform3DIdentity
            scaleAnimation.toValue = createCenterScaleTransform(for: omniBoxView, scale: 1.1)
            scaleAnimation.duration = duration
            scaleAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            
            let animationGroup = CAAnimationGroup()
            animationGroup.animations = [fadeAnimation, scaleAnimation]
            animationGroup.duration = duration
            animationGroup.fillMode = .forwards
            animationGroup.isRemovedOnCompletion = false
            
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.presentationGeneration == generation else { return }
                self.hasShown = false
                self.view.superview?.removeFromSuperview()
                omniBoxView.alphaValue = 0
                omniBoxView.layer?.removeAllAnimations()
            }
            
            omniBoxView.layer?.add(animationGroup, forKey: "hideAnimation")
            
            CATransaction.commit()
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard self.presentationGeneration == generation else { return }
            self.omniBoxController?.reset()
        }
        
    }
    
    private func showWithAnimation(frame: NSRect) {
        guard let omniBoxView = omniBoxController?.view else { return }

        let duration: TimeInterval = 0.2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        omniBoxView.frame = frame
        omniBoxView.alphaValue = 1.0
        omniBoxView.layer?.opacity = 1.0
        omniBoxView.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        
        let fadeAnimation = CABasicAnimation(keyPath: "opacity")
        fadeAnimation.fromValue = 0.0
        fadeAnimation.toValue = 1.0
        fadeAnimation.duration = duration
        fadeAnimation.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let scaleAnimation = CABasicAnimation(keyPath: "transform")
        scaleAnimation.fromValue = createCenterScaleTransform(for: omniBoxView, scale: 1.2)
        scaleAnimation.toValue = CATransform3DIdentity
        scaleAnimation.duration = duration
        scaleAnimation.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let animationGroup = CAAnimationGroup()
        animationGroup.animations = [fadeAnimation, scaleAnimation]
        animationGroup.duration = duration
        animationGroup.isRemovedOnCompletion = true

        CATransaction.begin()
        let generation = presentationGeneration
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.presentationGeneration == generation else { return }
            self.omniBoxController?.focusTextField()
            self.hasShown = true
            self.needsShowAnimation = false
        }
        
        omniBoxView.layer?.add(animationGroup, forKey: "showAnimation")
        CATransaction.commit()
    }
    
    private func showOmniboxReletiveToAdressView(_ size: NSSize) {
        guard let omniBoxView = omniBoxController?.view,
              let addressView = addressView else {
            return
        }

        if let newFrame = calculateFrameRelativeToAddressView(size: size, addressView: addressView) {
            if needsShowAnimation && animationOn {
                guard size.height > 52 else { return }
                showOmniBoxFromAddressbarWithAnimation(newFrame)
            } else {
                omniBoxView.alphaValue = shownAlpha
                omniBoxView.frame = newFrame
                needsShowAnimation = false
                hasShown = true
            }
        } else if !view.bounds.isEmpty {
            // A restored/reconfigured header may not have a usable anchor yet.
            // Keep the address-bar navigation target, but present a centered box.
            showFromAddressBar = false
            self.addressView = nil
            updateOmniBoxFrame(size)
            omniBoxView.alphaValue = shownAlpha
            hasShown = true
        }

    }

    /// An Omnibox opened empty appears together with its first rows instead of
    /// growing a moment after it is up: until then it is laid out unseen.
    private var shownAlpha: CGFloat {
        omniBoxController?.awaitsOpeningRows == true ? 0 : 1
    }
    
    private func calculateFrameRelativeToAddressView(size: NSSize, addressView: NSView) -> NSRect? {
        let parentBounds = view.bounds
        guard parentBounds.width > 0, parentBounds.height > 0,
              !addressView.bounds.isEmpty else { return nil }

        // `NSView.convert` is only defined within one window.
        guard addressView.window === view.window else { return nil }
        let addressFrameInParent = view.convert(addressView.bounds, from: addressView)

        let anchoredHeight = min(maxOmniBoxHeight, parentBounds.height)
        let actualHeight = min(size.height, anchoredHeight)

        let navigationAtTop = PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop

        // Keep the legacy layout aligned to the address bar width.
        var actualWidth: CGFloat
        if navigationAtTop {
            actualWidth = min(addressFrameInParent.width, parentBounds.width)
        } else {
            let minOmniBoxWidth: CGFloat = 460
            actualWidth = min(max(addressFrameInParent.width, minOmniBoxWidth), parentBounds.width)
            if actualWidth >= minOmniBoxWidth {
                actualWidth = actualWidth + 2
            }
        }

        let anchoredX = addressFrameInParent.minX
        let anchoredTop = addressFrameInParent.maxY

        let proposedY = anchoredTop - actualHeight

        let x = max(0, min(anchoredX, parentBounds.width - actualWidth)) - 1
        let y = max(0, min(proposedY, parentBounds.height - actualHeight)) + 2

        return NSRect(x: x, y: y, width: actualWidth, height: actualHeight)
    }
    
    private func showOmniBoxFromAddressbarWithAnimation(_ frame: NSRect) {
        guard let omniBoxView = omniBoxController?.view else { return }

        // Ensure the view has a backing layer
        if omniBoxView.layer == nil { omniBoxView.wantsLayer = true }

        let duration: TimeInterval = 0.25
        let minScale: CGFloat = 0.01

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        omniBoxView.frame = frame

        if let layer = omniBoxView.layer {
            let oldAnchor = layer.anchorPoint
            let newAnchor = CGPoint(x: 0, y: 1)
            if oldAnchor != newAnchor {
                let size = layer.bounds.size
                let dx = (newAnchor.x - oldAnchor.x) * size.width
                let dy = (newAnchor.y - oldAnchor.y) * size.height
                layer.anchorPoint = newAnchor
                layer.position = CGPoint(x: layer.position.x + dx, y: layer.position.y + dy)
            }
            layer.transform = CATransform3DIdentity
            layer.opacity = 1.0
        }

        omniBoxView.alphaValue = 1.0
        CATransaction.commit()

        let initialTransform = CATransform3DMakeScale(minScale, minScale, 1.0)

        let transformAnimation = CABasicAnimation(keyPath: "transform")
        transformAnimation.fromValue = initialTransform
        transformAnimation.toValue = CATransform3DIdentity
        transformAnimation.duration = duration
        transformAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let fadeAnimation = CABasicAnimation(keyPath: "opacity")
        fadeAnimation.fromValue = 0.0
        fadeAnimation.toValue = 1.0
        fadeAnimation.duration = duration
        fadeAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let animationGroup = CAAnimationGroup()
        animationGroup.animations = [fadeAnimation, transformAnimation]
        animationGroup.duration = duration
        animationGroup.isRemovedOnCompletion = true

        CATransaction.begin()
        let generation = presentationGeneration
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.presentationGeneration == generation else { return }
            self.omniBoxController?.focusTextField()
            self.hasShown = true
            self.needsShowAnimation = false
        }

        omniBoxView.layer?.add(animationGroup, forKey: "expandAnimation")

        CATransaction.commit()
    }

    private func hideOmniBoxWithoutAnimation() {
        omniBoxController?.view.alphaValue = 0.0
        parentView?.removeFromSuperview()
        hasShown = false
        showFromAddressBar = false
        omniBoxController?.reset()
    }
    
    private func hideOmniBoxFromAddressbarWithAnimation() {
        guard let omniBoxView = omniBoxController?.view else { return }
        
        guard animationOn else {
            hideOmniBoxWithoutAnimation()
            return
        }

        if omniBoxView.layer == nil { omniBoxView.wantsLayer = true }
        guard let layer = omniBoxView.layer else { return }

        let duration: TimeInterval = 0.25
        let minScale: CGFloat = 0.01

        layer.removeAnimation(forKey: "expandAnimation")

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let newAnchor = CGPoint(x: 0, y: 1)
        if layer.anchorPoint != newAnchor {
            let size = layer.bounds.size
            let dx = (newAnchor.x - layer.anchorPoint.x) * size.width
            let dy = (newAnchor.y - layer.anchorPoint.y) * size.height
            layer.anchorPoint = newAnchor
            layer.position = CGPoint(x: layer.position.x + dx, y: layer.position.y + dy)
        }

        layer.transform = CATransform3DIdentity
        layer.opacity = 1.0
        omniBoxView.alphaValue = 1.0

        CATransaction.commit()

        let transformAnimation = CABasicAnimation(keyPath: "transform")
        transformAnimation.fromValue = CATransform3DIdentity
        transformAnimation.toValue = CATransform3DMakeScale(minScale, minScale, 1.0)
        transformAnimation.duration = duration
        transformAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let fadeAnimation = CABasicAnimation(keyPath: "opacity")
        fadeAnimation.fromValue = 1.0
        fadeAnimation.toValue = 0.0
        fadeAnimation.duration = duration
        fadeAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let animationGroup = CAAnimationGroup()
        animationGroup.animations = [fadeAnimation, transformAnimation]
        animationGroup.duration = duration
        animationGroup.fillMode = .forwards
        animationGroup.isRemovedOnCompletion = false

        CATransaction.begin()
        let generation = presentationGeneration
        CATransaction.setCompletionBlock { [weak self, weak omniBoxView] in
            guard let self = self, self.presentationGeneration == generation,
                  let omniBoxView = omniBoxView else { return }
            if let layer = omniBoxView.layer {
                layer.removeAllAnimations()
                layer.transform = CATransform3DIdentity
                layer.opacity = 1.0
            }
            omniBoxView.alphaValue = 0.0
            self.parentView?.removeFromSuperview()
            self.hasShown = false
            self.showFromAddressBar = false
        }

        layer.add(animationGroup, forKey: "collapseAnimation")

        CATransaction.commit()
    }

    // Note: The anchorPoint change is localized to this view's layer and is safe because we compensate the position,
    // so the view's frame and layout are preserved and unaffected for other code.

    /// Create a scale transform anchored at the top-left corner.
    /// - Parameters:
    ///   - viewSize: Final view size.
    ///   - scale: Scale factor from `0.01` to `1.0`.
    /// - Returns: A transform that scales from the top-left corner.
    private func createTopLeftScaleTransform(viewSize: NSSize, scale: CGFloat) -> CATransform3D {
        let anchorX: CGFloat = 0
        let anchorY: CGFloat = viewSize.height

        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, anchorX, anchorY, 0)
        transform = CATransform3DScale(transform, scale, scale, 1.0)
        transform = CATransform3DTranslate(transform, -anchorX, -anchorY, 0)
        return transform
    }
    
    private func createCenterScaleTransform(for view: NSView, scale: CGFloat) -> CATransform3D {
        let bounds = view.bounds
        let centerX = bounds.width / 2
        let centerY = bounds.height / 2
        
        var transform = CATransform3DMakeTranslation(centerX, centerY, 0)
        transform = CATransform3DScale(transform, scale, scale, 1.0)
        transform = CATransform3DTranslate(transform, -centerX, -centerY, 0)
        
        return transform
    }
    
    private func setupSuggestionObserver() {
        guard let omniBoxController = omniBoxController else { return }
        
        omniBoxController.$contentSize
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newSize in
                self?.updateOmniBoxFrame(newSize)
            }
            .store(in: &cancellables)

        // Queued behind the row updates, so the panel has its final size. The
        // wait is read again here: a queued value may predate this opening.
        omniBoxController.awaitsOpeningRowsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.hasShown, self.omniBoxController?.awaitsOpeningRows == false else { return }
                self.updateOmniBoxFrame()
                self.omniBoxController?.view.alphaValue = 1
            }
            .store(in: &cancellables)
        
        let frameChangePublisher = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: view)
            .map { _ in () }
        
        let sidebarWidthPublisher = browserState?.sidebarWidthPublisher
            .map { _ in () }
            .eraseToAnyPublisher() ?? Empty<Void, Never>().eraseToAnyPublisher()
        
        let defaultsChanges = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .map { _ in () }
        let geometryChanges = frameChangePublisher
            .merge(with: sidebarWidthPublisher)
            .merge(with: defaultsChanges)
            .eraseToAnyPublisher()

        geometryChanges
            .map { [weak self] _ -> (CGRect, CGFloat, Bool) in
                (self?.view.bounds ?? .zero, self?.browserState?.sidebarWidth ?? 0, SidebarPosition.isOnRight)
            }
            .removeDuplicates { (previous: (CGRect, CGFloat, Bool), current: (CGRect, CGFloat, Bool)) in
                guard previous.0 == current.0 else { return false }
                guard previous.1 == current.1 else { return false }
                return previous.2 == current.2
            }
            .sink { [weak self] _ in
                self?.updateOmniBoxFrame()
            }
            .store(in: &cancellables)
    }
    
    private func updateOmniBoxFrame(_ newSize: NSSize? = nil) {
        guard let omniBoxView = omniBoxController?.view else { return }
        if showFromAddressBar {
            showOmniboxReletiveToAdressView(newSize ?? omniBoxController?.contentSize ?? .zero)
            return
        }

        let parentBounds = view.bounds
        guard parentBounds.width > 0, parentBounds.height > 0 else { return }
        let contentSize = newSize ??  omniBoxController?.contentSize ?? .zero
        let anchoredHeight = min(maxOmniBoxHeight, parentBounds.height)
        let actualHeight = min(contentSize.height, anchoredHeight)
        let horizontalInset = min(
            centeredHorizontalInset,
            parentBounds.width / 2
        )
        let availableWidth = max(
            parentBounds.width - horizontalInset * 2,
            0
        )
        let actualWidth = min(fixedBoxWidth ?? contentSize.width, availableWidth)

        let sidebarWidth = isDetachedFromHostWindow ? 0 : browserState?.sidebarWidth ?? 0
        let rightAreaWidth = parentBounds.width - sidebarWidth
        let proposedX: CGFloat
        if sidebarWidth == 0 || rightAreaWidth < actualWidth {
            proposedX = (parentBounds.width - actualWidth) / 2
        } else {
            proposedX = (SidebarPosition.isOnRight ? 0 : sidebarWidth) + (rightAreaWidth - actualWidth) / 2
        }
        let x = max(
            horizontalInset,
            min(
                proposedX,
                parentBounds.width - horizontalInset - actualWidth
            )
        )
        
        let anchoredTop = (parentBounds.height + anchoredHeight) / 2
        let proposedY = anchoredTop - actualHeight
        let y = max(0, min(proposedY, parentBounds.height - actualHeight))

        let newFrame = NSRect(x: x, y: y, width: actualWidth, height: actualHeight)
        if needsShowAnimation && animationOn {
            showWithAnimation(frame: newFrame)
        } else {
            omniBoxView.frame = newFrame
        }
    }
    
    private func handleKeyDown(event: NSEvent) -> NSEvent? {
        if event.keyCode == 53 {
            if omniBoxController?.fieldTakesEscape == true { return event }
            escapeDismissalPanel = view.window
            escapeDismissalWindow = view.window?.parent ?? view.window
            hideOmniBox()
            return nil
        }
        
        let isCommandKeyPressed = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(.command)
        let isReturnKey = event.keyCode == 36 || event.keyCode == 76
        if isCommandKeyPressed && isReturnKey {
            omniBoxController?.confirmSelection(commandKeyPressed: true)
            return nil
        }

        let keys = ShortcutsKey.eventKeys(for: event)
        if keys?.matches(Self.dismissalKey) == true || keys?.matches(Shortcuts.key(for: .IDC_CLOSE_TAB)) == true {
            hideOmniBox()
            return nil
        }

        if !isDetachedFromHostWindow, omniBoxController?.isComposingText != true,
           let action = browserState?.omniboxShortcutAction(for: event) {
            hideOmniBox()
            // After a Peek or Reader beneath has taken the keyboard back.
            DispatchQueue.main.async(execute: action)
            return nil
        }
        
        return event
    }
    
    deinit {
        finishSubmissionHandoff()
        if let keyboardMonitor {
            NSEvent.removeMonitor(keyboardMonitor)
        }
        NotificationCenter.default.removeObserver(self)
    }
}

extension OmniBoxContainerViewController: OmniBoxActionDelegate {
    func omniBoxDidClear() {
        hideOmniBox(fromAddressBar: false)
    }
}
