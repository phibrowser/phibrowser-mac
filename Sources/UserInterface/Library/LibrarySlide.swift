// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Holds Library at one side of a container, beside the page.
@MainActor
protocol LibraryHost: AnyObject {
    /// Slides `pane` in at `width`. A pane still sliding out turns around.
    /// The page beside it gets narrower or, with `pushesPage`, keeps its width and moves partly out of the window.
    func showLibrary(_ pane: LibraryPaneView, width: CGFloat, pushesPage: Bool, animated: Bool)
    /// Moves the page's edge to a new width of the open pane.
    func setLibraryWidth(_ width: CGFloat, pushesPage: Bool, animated: Bool)
    /// Slides the pane out and the page back, then removes the pane. Not animated, it also lands a slide on its way.
    func hideLibrary(animated: Bool)
}

extension LibraryHost {
    func showLibrary(_ pane: LibraryPaneView, width: CGFloat, animated: Bool) {
        showLibrary(pane, width: width, pushesPage: false, animated: animated)
    }

    func setLibraryWidth(_ width: CGFloat, animated: Bool) {
        setLibraryWidth(width, pushesPage: false, animated: animated)
    }
}

/// Library's place beside the page: its content on the sidebar's backdrop, with the shadow an edge-to-edge page casts on it.
final class LibraryPaneView: BackdropContainerView {
    let content: NSView
    private let pageEdgeShadow = PageCardEdgeShadowView(cardPosition: .beyondTrailingEdge)
    private var pageEdgeConstraints: [NSLayoutConstraint] = []
    private var pageOnLeft: Bool?

    init(content: NSView, themeSource: ThemeStateProvider) {
        self.content = content
        super.init()
        subtreeThemeSource = themeSource
        clipsToBounds = true
        content.wantsLayer = true
        content.translatesAutoresizingMaskIntoConstraints = false
        pageEdgeShadow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        addSubview(pageEdgeShadow)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            pageEdgeShadow.topAnchor.constraint(equalTo: topAnchor),
            pageEdgeShadow.bottomAnchor.constraint(equalTo: bottomAnchor),
            pageEdgeShadow.widthAnchor.constraint(equalToConstant: PageCardEdgeShadowView.shadowRadius * 4),
        ])
        updatePageEdgeShadow(WebContentLayout(), visible: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }

    func updatePageEdgeShadow(_ layout: WebContentLayout, visible: Bool) {
        pageEdgeShadow.isHidden = !visible || !layout.showsContentShadow
        pageEdgeShadow.cornerRadius = layout.containerCornerRadius
        guard pageOnLeft != layout.sidebarOnRight else { return }
        pageOnLeft = layout.sidebarOnRight
        NSLayoutConstraint.deactivate(pageEdgeConstraints)
        pageEdgeConstraints = [layout.sidebarOnRight
            ? pageEdgeShadow.leftAnchor.constraint(equalTo: leftAnchor)
            : pageEdgeShadow.rightAnchor.constraint(equalTo: rightAnchor)]
        NSLayoutConstraint.activate(pageEdgeConstraints)
        pageEdgeShadow.needsLayout = true
    }
}

/// Library's motion beside the page: it opens, closes and changes width.
///
/// As in a sidebar toggle (`ShellSplitView.slideColumn`) the frames stay put
/// while Core Animation moves the layers: the pane slides, and a mask on the
/// page draws the card's near edge beside it. The page itself is laid out in
/// a few steps. All of it runs on one spring from one commit.
/// A page that Library pushes out of the window moves as a layer too, with no
/// mask and no layout on the way.
@MainActor
final class LibrarySlide {
    /// A critically damped spring.
    struct Timing {
        let response: TimeInterval
        let duration: TimeInterval

        /// Opening and closing.
        static let slide = Timing(response: 0.205, duration: 0.32)
        /// Changing width between sections.
        static let resize = Timing(response: 0.15, duration: 0.24)

        /// The share of the way covered `time` after the start.
        func progress(at time: TimeInterval) -> CGFloat {
            let omega = 2 * .pi / response
            return time >= duration ? 1 : CGFloat(1 - (1 + omega * time) * exp(-omega * time))
        }
    }

    private static let animationKey = "library.slide"
    private static let pageStepInterval: TimeInterval = 0.04
    private static let completionMargin: TimeInterval = 0.3

    /// Distances from the container's edge on Library's side.
    struct Position: Equatable {
        /// The page card's near edge.
        var pageEdge: CGFloat
        /// How far the pane is moved out past the container's edge.
        var paneOffset: CGFloat
        /// How far Library's content stays behind while the pane moves out: all of it when only the width changes.
        var contentOffset: CGFloat = 0
        /// The opacity of the tabs Library slides over.
        var tabsOpacity: CGFloat = 0
    }

    struct Scene {
        let container: NSView
        let onRight: Bool
        let pane: LibraryPaneView
        /// The sidebar column under the pane, when it shows during the slide.
        var column: NSView?
        var tabs: NSView?
        /// The page as a whole, already at its end frame, when it moves instead of changing width.
        var page: NSView?
        let card: ShellSplitView.SlidingPageCard?
        /// Lays the page out this far in from the card's near edge.
        let layOutPage: (CGFloat) -> Void
    }

    private struct Flight {
        let scene: Scene
        let from: Position
        let to: Position
        let mask: CALayer?
        var isCommitted = false
    }

    private var flight: Flight?
    private var generation = 0

    var isRunning: Bool { flight != nil }
    /// The slide in flight moves the page instead of changing its width.
    var movesPage: Bool { flight?.scene.page != nil }

    static func shouldAnimate(in view: NSView) -> Bool {
        view.window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// What is on screen right now; nil without a slide.
    var position: Position? {
        guard let flight else { return nil }
        guard flight.isCommitted else { return flight.from }
        func shown(_ layer: CALayer?, _ keyPath: String) -> CGFloat? {
            guard let layer else { return nil }
            return ((layer.presentation() ?? layer).value(forKeyPath: keyPath) as? NSNumber).map { CGFloat($0.doubleValue) }
        }
        let translation = "transform.translation.x"
        let outward: CGFloat = flight.scene.onRight ? 1 : -1
        let edge = flight.scene.page != nil
            ? shown(flight.scene.page?.layer, translation).map { flight.to.pageEdge - $0 * outward }
            : shown(flight.mask, translation).map { flight.scene.onRight ? flight.scene.container.bounds.width - $0 : $0 }
        return Position(
            pageEdge: edge ?? flight.to.pageEdge,
            paneOffset: shown(flight.scene.pane.layer, translation).map { $0 * outward } ?? flight.to.paneOffset,
            contentOffset: shown(flight.scene.pane.content.layer, translation).map { -$0 * outward } ?? flight.to.contentOffset,
            tabsOpacity: shown(flight.scene.tabs?.layer, "opacity") ?? flight.to.tabsOpacity)
    }

    /// Runs from `from` to `to`, then calls `completion`, whose caller sets the frames' end state and calls `end()`
    /// in that turn: the layers hold the end position until then.
    func run(_ scene: Scene, from: Position, to: Position, timing: Timing = .slide, completion: @escaping () -> Void) {
        end()
        let run = generation
        func animate(_ layer: CALayer?, _ keyPath: String = "transform.translation.x", from: CGFloat, to: CGFloat) {
            Self.animate(layer, keyPath, from: from, to: to, timing: timing)
        }
        let land: () -> Void = { [weak self] in
            guard let self, self.generation == run, self.flight != nil else { return }
            completion()
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock(land)
        let outward: CGFloat = scene.onRight ? 1 : -1
        animate(scene.pane.layer, from: outward * from.paneOffset, to: outward * to.paneOffset)
        animate(scene.pane.content.layer, from: -outward * from.contentOffset, to: -outward * to.contentOffset)
        if let column = scene.column {
            // A column wider than Library leaves the page's way.
            func offset(_ position: Position) -> CGFloat { outward * max(0, column.frame.width - position.pageEdge) }
            animate(column.layer, from: offset(from), to: offset(to))
        }
        animate(scene.tabs?.layer, "opacity", from: from.tabsOpacity, to: to.tabsOpacity)
        animate(scene.page?.layer, from: outward * (to.pageEdge - from.pageEdge), to: 0)
        let mask = scene.card?.installMask(in: scene.container.bounds.size, onRight: scene.onRight)
        func edge(_ position: Position) -> CGFloat {
            scene.onRight ? scene.container.bounds.width - position.pageEdge : position.pageEdge
        }
        animate(mask, from: edge(from), to: edge(to))
        CATransaction.commit()
        flight = Flight(scene: scene, from: from, to: to, mask: mask)
        // Until the commit the presentation layers answer for what was on screen before.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == run else { return }
            self.flight?.isCommitted = true
        }

        // The page is never laid out narrower than its card shows: a widening one takes its end width now.
        let margin = scene.card?.margin ?? 0
        if scene.page != nil {
            scene.layOutPage(0)
        } else if to.pageEdge > from.pageEdge {
            scene.layOutPage(max(0, from.pageEdge - margin).rounded(.down))
            followEdge(margin: margin, run: run)
        } else {
            scene.layOutPage(max(0, to.pageEdge - margin).rounded(.down))
        }
        // Core Animation may never call the completion block.
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.duration + Self.completionMargin, execute: land)
    }

    /// Takes the slide off, leaving the views at their frames.
    func end() {
        generation += 1
        guard let flight else { return }
        self.flight = nil
        let scene = flight.scene
        for layer in [scene.pane.layer, scene.pane.content.layer, scene.column?.layer, scene.tabs?.layer, scene.page?.layer] {
            layer?.removeAnimation(forKey: Self.animationKey)
        }
        if let mask = flight.mask { scene.card?.removeMask(mask) }
        scene.layOutPage(0)
    }

    private static func animate(_ layer: CALayer?, _ keyPath: String, from: CGFloat, to: CGFloat, timing: Timing) {
        guard let layer else { return }
        let spring = CASpringAnimation(perceptualDuration: timing.response, bounce: 0)
        spring.keyPath = keyPath
        spring.fromValue = from
        spring.toValue = to
        spring.duration = timing.duration
        spring.fillMode = .both
        spring.isRemovedOnCompletion = false
        layer.add(spring, forKey: animationKey)
    }

    private func followEdge(margin: CGFloat, run: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pageStepInterval) { [weak self] in
            guard let self, self.generation == run, let flight = self.flight, let position = self.position else { return }
            flight.scene.layOutPage(max(0, position.pageEdge - margin).rounded(.down))
            if flight.to.pageEdge - position.pageEdge > 0.5 { self.followEdge(margin: margin, run: run) }
        }
    }
}
