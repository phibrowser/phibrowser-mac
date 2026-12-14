// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// Holds the native traffic lights at a fixed distance below the top of the
/// window, with an optional leading centre for alignment to sidebar icons,
/// without reparenting or redrawing them. A trailing centre instead puts them
/// in the window's top-right corner in right-to-left order, close outermost.
///
/// The titlebar's layout direction follows the side the lights are on, so
/// AppKit orders them itself and anchors what it attaches to them to the same
/// side: the window-sharing button shown while the window is captured covers
/// the group from the close button inward, and runs past the window edge when
/// the group is mirrored inside a left-to-right titlebar.
///
/// The placement is absolute, not an offset from AppKit's: the titlebar height
/// Chromium reports is what AppKit centres the discs in, and anything that
/// re-heights or re-tiles that titlebar mid-session would leave a remembered
/// offset describing the wrong place. Asking for a distance from the top of
/// the window instead means every re-assert lands on the same line whatever
/// AppKit has just done.
///
/// AppKit owns the buttons' frames and restores them whenever it re-tiles the
/// titlebar (live resize, becoming key, navigation, fullscreen exit, …), so
/// this positioner re-asserts the shifted placement from observers on every
/// event known to trigger a restore. The titlebar container is grown to keep
/// the moved buttons inside it for hit-testing, and tracking areas are
/// refreshed so hover keeps working.
///
/// Hosted windows keep one positioner on their shell; standalone windows keep
/// it on `SpaceSessionWindowController`. A layout change restores AppKit's placement
/// before rebuilding the positioner for the new chrome row.
@MainActor
final class TrafficLightPositioner: NSObject {
    private static let buttonTypes: [NSWindow.ButtonType] = [
        .closeButton,
        .miniaturizeButton,
        .zoomButton,
    ]

    private weak var window: NSWindow?
    private weak var observedTitlebarContainer: NSView?
    private var observedTrafficLightButtons: [NSButton] = []
    private var titleObservation: NSKeyValueObservation?
    /// Where the discs' centre line should sit, as a distance from the top of
    /// the window.
    private let centerFromWindowTop: CGFloat
    private let centerFromWindowLeading: CGFloat?
    /// The close button's centre from the window's trailing edge; when set,
    /// the group runs from there toward the leading edge.
    private let centerFromWindowTrailing: CGFloat?
    /// The pre-shift placement, captured on the first apply so
    /// `stop(restoringPlacement: true)` can hand the titlebar back to AppKit
    /// exactly as it was found.
    private var originalTopMargin: CGFloat?
    private var originalContainerHeight: CGFloat?
    private var originalLeadingMargins: [CGFloat] = []
    private var isApplying = false
    /// Set when AppKit moves a light while `apply()` is still writing, so the
    /// move is corrected once the write finishes instead of being dropped.
    private var needsReapply = false
    /// Enough for AppKit re-tiling the three lights one at a time around our
    /// writes; bounds the loop should AppKit ever keep moving them.
    private static let maxApplyPasses = 4
    private var preFlushObserver: CFRunLoopObserver?
    /// Ahead of AppKit's flush observer, which sits at a large positive order,
    /// so the correction is in the frame AppKit is about to present.
    private static let preFlushObserverOrder: CFIndex = -1

    init(window: NSWindow, centerFromWindowTop: CGFloat, centerFromWindowLeading: CGFloat? = nil,
         centerFromWindowTrailing: CGFloat? = nil) {
        self.window = window
        self.centerFromWindowTop = centerFromWindowTop
        self.centerFromWindowLeading = centerFromWindowLeading
        self.centerFromWindowTrailing = centerFromWindowTrailing
        super.init()
    }

    /// A browser window's lights on the chrome row of `layout`: at the
    /// sidebar's outer corner, which is the window's top-right in the
    /// right-sidebar layout.
    convenience init(window: NSWindow, layout: WebContentLayout) {
        let rowCenter = SpaceSessionWindowController.chromeRowCenter(
            for: layout.layoutMode,
            edgeToEdgeEnabled: layout.edgeToEdgeEnabled
        )
        let edgeCenter: CGFloat? = layout.layoutMode == .balanced ? 22 : nil
        self.init(
            window: window,
            centerFromWindowTop: rowCenter,
            centerFromWindowLeading: layout.sidebarOnRight ? nil : edgeCenter,
            centerFromWindowTrailing: layout.sidebarOnRight ? edgeCenter ?? rowCenter : nil
        )
    }

    func start() {
        guard let window else { return }
        window.setTitlebarLayoutDirection(centerFromWindowTrailing == nil ? .leftToRight : .rightToLeft)
        window.layoutIfNeeded()
        let notifications: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didResizeNotification,
        ]
        for notification in notifications {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowLayoutDidChange),
                name: notification,
                object: window
            )
        }
        titleObservation = window.observe(\.title, options: [.new]) {
            [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.apply()
            }
        }
        startPreFlushReassert()
        apply()
        DispatchQueue.main.async { [weak self] in
            self?.apply()
        }
    }

    /// Re-asserts once per run-loop pass, ahead of the window flush.
    ///
    /// The notifications above only cover re-tiles AppKit announces. It does
    /// not announce all of them — parenting the shared-window button onto a
    /// window being captured puts the discs back with no notification we
    /// observe — and correcting that one pass later is a correction the eye
    /// catches: the disc is seen at AppKit's line before it is seen at ours.
    ///
    /// A `beforeWaiting` observer ordered ahead of AppKit's own flush observer
    /// runs late enough to be after whatever moved them and early enough to be
    /// in the same presented frame, so the intermediate placement is corrected
    /// before it is ever drawn. `apply()` returns without writing a frame when
    /// the placement already holds, and reuses the buttons it last found
    /// rather than searching the window for them, which is what makes running
    /// it this often affordable.
    ///
    /// Core Animation commits on run-loop exit as well as before waiting, and
    /// the loop can exit without ever waiting — a click run through a nested
    /// event loop, such as pinning the floating sidebar — so the observer
    /// watches both, or AppKit's placement is committed on exit and stays on
    /// screen until the next wake.
    private func startPreFlushReassert() {
        guard preFlushObserver == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(
            nil,
            CFRunLoopActivity.beforeWaiting.rawValue
                | CFRunLoopActivity.exit.rawValue,
            true,
            Self.preFlushObserverOrder
        ) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.apply()
            }
        }
        preFlushObserver = observer
        if let observer {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    private func stopPreFlushReassert() {
        guard let preFlushObserver else { return }
        CFRunLoopRemoveObserver(
            CFRunLoopGetMain(),
            preFlushObserver,
            .commonModes
        )
        self.preFlushObserver = nil
    }

    /// Detaches every observer and stops holding the buttons. With
    /// `restoringPlacement` true (and the window not fullscreen), also puts
    /// the titlebar container and buttons back where AppKit had them; pass
    /// false when AppKit is about to rebuild the titlebar itself (a
    /// fullscreen transition), which restores the default placement on its
    /// own.
    func stop(restoringPlacement: Bool) {
        stopPreFlushReassert()
        titleObservation?.invalidate()
        titleObservation = nil
        NotificationCenter.default.removeObserver(self)

        defer {
            observedTitlebarContainer = nil
            observedTrafficLightButtons = []
            originalTopMargin = nil
            originalContainerHeight = nil
            originalLeadingMargins = []
        }

        guard restoringPlacement,
              let window,
              !window.styleMask.contains(.fullScreen),
              let originalTopMargin,
              let originalContainerHeight,
              let titlebarContainer = observedTitlebarContainer,
              let containerSuperview = titlebarContainer.superview else {
            return
        }

        var containerFrame = titlebarContainer.frame
        containerFrame.size.height = originalContainerHeight
        containerFrame.origin.y = containerSuperview.bounds.maxY
            - originalContainerHeight
        titlebarContainer.setFrameOrigin(containerFrame.origin)
        titlebarContainer.setFrameSize(containerFrame.size)

        for (button, originalLeadingMargin) in zip(observedTrafficLightButtons, originalLeadingMargins) {
            guard let buttonSuperview = button.superview else { continue }
            let targetOriginInContainer = NSPoint(
                x: titlebarContainer.convert(NSPoint(x: originalLeadingMargin, y: 0), from: nil).x,
                y: titlebarContainer.bounds.maxY - originalTopMargin
                    - button.frame.height
            )
            button.setFrameOrigin(
                buttonSuperview.convert(
                    targetOriginInContainer,
                    from: titlebarContainer
                )
            )
            button.updateTrackingAreas()
        }
        titlebarContainer.updateTrackingAreas()
    }

    /// Re-asserts the placement, repeating while AppKit moved a light during
    /// the previous write.
    ///
    /// AppKit re-tiles the lights one after another (on the sidebar expanding,
    /// close, then miniaturize, then zoom), and each move reaches here
    /// synchronously through `nativeTitlebarFrameDidChange`. A move that lands
    /// while this is still writing used to be dropped by the re-entrancy
    /// guard, and when that move was the last of AppKit's pass — zoom — no
    /// later notification came to correct it: the disc was committed on
    /// AppKit's line and stayed there for the rest of the sidebar animation.
    func apply() {
        guard !isApplying else {
            needsReapply = true
            return
        }
        var passes = 0
        repeat {
            needsReapply = false
            applyOnce()
            passes += 1
        } while needsReapply && passes < Self.maxApplyPasses
    }

    private func applyOnce() {
        guard let window,
              !window.styleMask.contains(.fullScreen) else { return }
        let buttons = cachedTrafficLightButtons(in: window)
            ?? Self.buttonTypes.compactMap { window.titlebarButton($0) }
        guard buttons.count == Self.buttonTypes.count,
              let closeButton = buttons.first,
              let closeButtonSuperview = closeButton.superview,
              let titlebarContainer = closeButton.superview?.superview,
              let containerSuperview = titlebarContainer.superview else {
            return
        }
        observeFrameChanges(
            of: titlebarContainer,
            trafficLightButtons: buttons
        )
        isApplying = true
        defer { isApplying = false }

        let buttonHeight = closeButton.frame.height
        if originalTopMargin == nil {
            let closeFrameInContainer = closeButtonSuperview.convert(
                closeButton.frame,
                to: titlebarContainer
            )
            originalTopMargin = titlebarContainer.bounds.maxY
                - closeFrameInContainer.maxY
            originalContainerHeight = titlebarContainer.frame.height
            originalLeadingMargins = buttons.map { $0.convert($0.bounds, to: nil).minX }
        }
        // Derived on every pass instead of remembered. The container is pinned
        // to the top of the frame view just below, so a margin measured from
        // its top is a margin from the top of the window — and one AppKit
        // cannot invalidate by changing its own idea of the titlebar.
        let targetTopMargin = max(0, centerFromWindowTop - buttonHeight / 2)
        let targetLeadingMargin = centerFromWindowLeading.map {
            max(0, $0 - closeButton.frame.width / 2)
        } ?? targetTopMargin
        let windowWidth = window.frame.width
        let trailingCenter = centerFromWindowTrailing
        func targetMinX(_ index: Int, _ button: NSButton) -> CGFloat {
            let offset = originalLeadingMargins[index] - originalLeadingMargins[0]
            guard let trailingCenter else { return targetLeadingMargin + offset }
            // By magnitude: the margins may have been captured from a group
            // still mirrored, as a full-screen exit can leave it.
            return windowWidth - trailingCenter - abs(offset) - button.frame.width / 2
        }

        // Every button, not just the leading one. AppKit does not always put
        // the three back together — installing the shared-window button on a
        // window being captured restores miniaturize and zoom while leaving
        // close where it was found — so a check that trusts one disc to speak
        // for the group reports that the placement holds and returns with the
        // other two still on AppKit's line.
        let placementHolds = abs(
            titlebarContainer.frame.height - (buttonHeight + 2 * targetTopMargin)
        ) < 0.01 && buttons.enumerated().allSatisfy { index, button in
            guard let superview = button.superview else { return false }
            let frameInContainer = superview.convert(
                button.frame,
                to: titlebarContainer
            )
            return abs(
                titlebarContainer.bounds.maxY
                    - frameInContainer.maxY - targetTopMargin
            ) < 0.01 && abs(
                button.convert(button.bounds, to: nil).minX - targetMinX(index, button)
            ) < 0.01
        }
        if placementHolds { return }

        var containerFrame = titlebarContainer.frame
        containerFrame.size.height = buttonHeight + 2 * targetTopMargin
        containerFrame.origin.y = containerSuperview.bounds.maxY
            - containerFrame.height
        titlebarContainer.setFrameOrigin(containerFrame.origin)
        titlebarContainer.setFrameSize(containerFrame.size)

        for (index, button) in buttons.enumerated() {
            guard let buttonSuperview = button.superview else { continue }
            // Move the group together while preserving AppKit's button spacing.
            let targetOriginInContainer = NSPoint(
                x: titlebarContainer.convert(NSPoint(x: targetMinX(index, button), y: 0), from: nil).x,
                y: titlebarContainer.bounds.minY + targetTopMargin
            )
            button.setFrameOrigin(
                buttonSuperview.convert(
                    targetOriginInContainer,
                    from: titlebarContainer
                )
            )
            button.updateTrackingAreas()
        }
        titlebarContainer.updateTrackingAreas()
    }

    /// The buttons `observeFrameChanges` last recorded, while they still sit
    /// where they were found; nil once AppKit has replaced any of them.
    ///
    /// `titlebarButton` searches the window's view tree, and
    /// `apply()` runs on every run-loop pass of every window. Every check here
    /// is a property read, so only a pass after AppKit rebuilt the titlebar
    /// pays for the search.
    private func cachedTrafficLightButtons(in window: NSWindow) -> [NSButton]? {
        guard observedTrafficLightButtons.count == Self.buttonTypes.count,
              let titlebarContainer = observedTitlebarContainer,
              observedTrafficLightButtons.allSatisfy({
                  $0.window === window && $0.superview != nil
              }),
              observedTrafficLightButtons[0].superview?.superview
                === titlebarContainer else {
            return nil
        }
        return observedTrafficLightButtons
    }

    @objc private func windowLayoutDidChange(_ notification: Notification) {
        apply()
    }

    @objc private func nativeTitlebarFrameDidChange(
        _ notification: Notification
    ) {
        apply()
    }

    private func observeFrameChanges(
        of titlebarContainer: NSView,
        trafficLightButtons: [NSButton]
    ) {
        let hierarchyChanged = observedTitlebarContainer !== titlebarContainer
            || observedTrafficLightButtons.count != trafficLightButtons.count
            || !zip(observedTrafficLightButtons, trafficLightButtons)
                .allSatisfy { $0 === $1 }
        guard hierarchyChanged else { return }

        if let observedTitlebarContainer {
            NotificationCenter.default.removeObserver(
                self,
                name: NSView.frameDidChangeNotification,
                object: observedTitlebarContainer
            )
        }
        for button in observedTrafficLightButtons {
            NotificationCenter.default.removeObserver(
                self,
                name: NSView.frameDidChangeNotification,
                object: button
            )
        }
        observedTitlebarContainer = titlebarContainer
        observedTrafficLightButtons = trafficLightButtons

        // AppKit restores these frames during live resize and navigation.
        // Reapply synchronously so its default position is never presented.
        let observedViews = [titlebarContainer]
            + trafficLightButtons.map { $0 as NSView }
        for view in observedViews {
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(nativeTitlebarFrameDidChange),
                name: NSView.frameDidChangeNotification,
                object: view
            )
        }
    }

    deinit {
        if let preFlushObserver {
            CFRunLoopRemoveObserver(
                CFRunLoopGetMain(),
                preFlushObserver,
                .commonModes
            )
        }
        NotificationCenter.default.removeObserver(self)
    }
}

private extension NSWindow {
    private static let setTitlebarLayoutDirectionSelector = NSSelectorFromString("setPhiTitlebarLayoutDirection:")

    /// Sets the titlebar's layout direction on a window that takes one: the
    /// shell window, or a Chromium browser window.
    func setTitlebarLayoutDirection(_ direction: NSUserInterfaceLayoutDirection) {
        let selector = Self.setTitlebarLayoutDirectionSelector
        guard windowTitlebarLayoutDirection != direction, responds(to: selector) else { return }
        perform(selector, with: NSNumber(value: direction.rawValue))
        // A title visibility change is the only re-tile found that puts the
        // buttons on the new side right away; both writes land before the
        // next display, so the title is never drawn.
        let visibility = titleVisibility
        titleVisibility = visibility == .hidden ? .visible : .hidden
        titleVisibility = visibility
    }
}
