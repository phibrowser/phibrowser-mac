// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// Keeps a Space instance's content surface (chromium ADR 0014) told the
/// corner radii, stacking order, rect and visible part of every web view in
/// its hosting container, as views tells `NativeViewHostMac` upstream.
///
/// It reconciles once per run-loop pass, as `TrafficLightPositioner` does
/// with the traffic lights. Mounting a web view, restacking a tab's view, a
/// layout pass, docking DevTools and opening the AI Chat panel can each
/// change what the surface has to be told, an animation that moves only a
/// web view's ancestors (the AI Chat panel's slide) changes it every frame,
/// a web view the surface attaches again starts out square and on top, and
/// one moved to another host has placed itself where it joined the window;
/// mounted controllers supply candidate pages through `contentSurfaceTabs`,
/// alongside the placeholder wrapper. Each pass checks their actual ancestry
/// and geometry. New mounting paths must expose their pages as candidates,
/// including pages still mounted while a model change awaits view teardown.
/// A pass with nothing new sends nothing, since each send makes Chromium
/// draw a frame.
@MainActor
final class ContentSurfaceHosting {
    /// What one web view's host is told: the radii of its four on-screen
    /// corners, its stacking order among the web views of the container,
    /// where it is and the part of it that shows.
    struct Hosting: Equatable {
        var topLeft: CGFloat = 0
        var topRight: CGFloat = 0
        var bottomRight: CGFloat = 0
        var bottomLeft: CGFloat = 0
        var zOrder = 0
        /// The web view's rect in the window, flipped to a top-left origin by
        /// the window's height, as Chromium keeps a view's bounds in its window.
        var frame: CGRect = .zero
        /// The part of `frame` its clipping ancestors leave visible, in the
        /// same coordinates; empty when none is.
        var clip: CGRect = .zero
    }

    private struct Sent {
        weak var address: NSObject?
        var hosting: Hosting
        /// The web view's superview when `hosting` was sent. A web view moved
        /// to another host since, e.g. the AI Chat panel shared by the two
        /// panes of a split, reported its bounds on joining the window, before
        /// that host was laid out, and the surface placed it there. So
        /// `hosting` no longer holds, even when the web view ends up where it
        /// was.
        weak var superview: NSView?
        var presentationGeneration: UInt64?
    }

    private weak var container: NSView?
    /// The surface's view: in `container`, or in the overlay of a page
    /// lifted into content fullscreen (`update`).
    private weak var surfaceView: NSView?
    private weak var browserState: BrowserState?
    private let hostedTabs: () -> [Tab]
    private var observer: CFRunLoopObserver?
    /// Last `Hosting` sent, keyed by address.
    private var sent: [ObjectIdentifier: Sent] = [:]
    /// The surface's view's superview when `sent` was recorded. When the
    /// view moves (lent to a page in content fullscreen, reclaimed),
    /// Chromium settles every web view below its new superview, and one
    /// that was off the surface gets a new host item, square and on top.
    /// One mounted while the view was away is such a view, and Chromium
    /// ignored what it was told meanwhile; so `sent` no longer holds.
    private weak var sentUnder: NSView?
    /// Set while the page container holds the surface's view at its frame
    /// from before an extension side panel slides in
    /// (`WebContentContainerViewController`), so the surface keeps room for
    /// a page that narrows with its card on every frame. Passes go on
    /// meanwhile (`clippingRect(of:)`).
    var isHeld = false
    /// Whether the framework takes a web view's rect and visible part
    /// (`setContentHosting(_:frameInWindow:…)`). An older one takes only the
    /// radii and the z order, so only those are compared and sent: a move
    /// sends it nothing. Asked once, on the first pass with a bridge; tests
    /// set it.
    var takesPlacement: Bool?
    /// Replaces the bridge sends in tests.
    var sendForTesting: ((_ address: NSObject, _ hosting: Hosting) -> Void)?

    /// After AppKit's flush observer, so the views are laid out.
    private static let observerOrder = CFIndex.max

    /// How much wider a page is rounded at a corner it shares with the agent
    /// operating mask (`EdgeFogOverlayView`). The mask is clipped by AppKit
    /// and the page rounded by Chromium, each anti-aliasing the same arc on
    /// its own, so the arc's outermost pixel lets a trace of page through
    /// just outside the mask's ring. Rounded this much wider, the page's arc
    /// sits inside the mask's, and the gap left falls under the 2pt ring.
    static let agentMaskCornerOutset: CGFloat = 2

    init(container: NSView, surfaceView: NSView, browserState: BrowserState?,
         hostedTabs: @escaping () -> [Tab]) {
        self.container = container
        self.surfaceView = surfaceView
        self.browserState = browserState
        self.hostedTabs = hostedTabs
        let observer = CFRunLoopObserverCreateWithHandler(
            nil,
            CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
            true,
            Self.observerOrder
        ) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.update()
            }
        }
        self.observer = observer
        if let observer {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    deinit {
        if let observer {
            CFRunLoopObserverInvalidate(observer)
        }
    }

    /// The stacking order is the web views' back-to-front order below the
    /// container, so docked DevTools, mounted below its page, stays below it.
    /// Only the current tab's views are mounted there, so the web views of
    /// two tabs never overlap. A page lifted into content fullscreen takes
    /// the surface's view with it into an overlay over the window
    /// (`WebContentViewController.applyContentFullscreenState`): its web
    /// views are enumerated below that overlay, above every web view left in
    /// the container, and with no rounded ancestor up there they go square.
    private func update() {
        guard let container, let browserState,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              let window = container.window,
              !container.isHiddenOrHasHiddenAncestor else {
            // A web view attached again meanwhile has lost what it was told.
            sent.removeAll()
            return
        }
        if takesPlacement == nil {
            // Its twin addressed by web view came with it.
            takesPlacement = bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setContentHosting(
                _:frameInWindow:clipInWindow:topLeftRadius:topRightRadius:bottomRightRadius:bottomLeftRadius:zOrder:)))
        }
        let sendsPlacement = takesPlacement == true
        if surfaceView?.superview !== sentUnder {
            sent.removeAll()
            sentUnder = surfaceView?.superview
        }
        let mounted = mountedWebViews(in: window, container: container, browserState: browserState)

        var nowSent: [ObjectIdentifier: Sent] = [:]
        for (zOrder, item) in mounted.enumerated() {
            var hosting = Self.hosting(of: item.webView, zOrder: zOrder, below: item.root,
                                       windowHeight: window.frame.height)
            if !sendsPlacement {
                hosting.frame = .zero
                hosting.clip = .zero
            }
            let key = ObjectIdentifier(item.address)
            let generation = (item.webView.superview as? WebContentHostView)?.presentationGeneration
            if sent[key]?.address !== item.address || sent[key]?.hosting != hosting
                || sent[key]?.presentationGeneration != generation
                || (sendsPlacement && sent[key]?.superview !== item.webView.superview) {
                if let sendForTesting {
                    sendForTesting(item.address, hosting)
                } else if let wrapper = item.address as? WebContentWrapper {
                    if sendsPlacement {
                        bridge.setContentHosting?(wrapper,
                                                  frameInWindow: hosting.frame,
                                                  clipInWindow: hosting.clip,
                                                  topLeftRadius: hosting.topLeft,
                                                  topRightRadius: hosting.topRight,
                                                  bottomRightRadius: hosting.bottomRight,
                                                  bottomLeftRadius: hosting.bottomLeft,
                                                  zOrder: hosting.zOrder)
                    } else {
                        bridge.setContentHosting?(wrapper,
                                                  topLeftRadius: hosting.topLeft,
                                                  topRightRadius: hosting.topRight,
                                                  bottomRightRadius: hosting.bottomRight,
                                                  bottomLeftRadius: hosting.bottomLeft,
                                                  zOrder: hosting.zOrder)
                    }
                } else if sendsPlacement {
                    bridge.setContentHosting?(forWebView: item.webView,
                                              frameInWindow: hosting.frame,
                                              clipInWindow: hosting.clip,
                                              topLeftRadius: hosting.topLeft,
                                              topRightRadius: hosting.topRight,
                                              bottomRightRadius: hosting.bottomRight,
                                              bottomLeftRadius: hosting.bottomLeft,
                                              zOrder: hosting.zOrder)
                } else {
                    bridge.setContentHosting?(forWebView: item.webView,
                                              topLeftRadius: hosting.topLeft,
                                              topRightRadius: hosting.topRight,
                                              bottomRightRadius: hosting.bottomRight,
                                              bottomLeftRadius: hosting.bottomLeft,
                                              zOrder: hosting.zOrder)
                }
            }
            nowSent[key] = Sent(address: item.address, hosting: hosting,
                                superview: item.webView.superview, presentationGeneration: generation)
        }
        sent = nowSent
    }

    /// The visible part of every web view the surface draws, in the window
    /// from its top left (`Hosting.clip`), keyed by its address.
    /// `WebContentContainerViewController` notes them as the window starts
    /// into or out of full screen: until Chromium draws again, the
    /// surface's last frame keeps drawing each page there.
    func pageClips() -> [ObjectIdentifier: CGRect] {
        Dictionary(shownPages().map { ($0.key, $0.hosting.clip) }, uniquingKeysWith: { first, _ in first })
    }

    /// The visible part of every web view the surface draws, with the
    /// corners the surface gives it (`hosting(of:)`), in `view`'s
    /// coordinates, kept to where the page drew when `drawn` was noted
    /// (`pageClips()`). The pages of a split each stay where they were, so
    /// the left page of a split leaving full screen, still wider than the
    /// new window, would otherwise show in both panes. An edge the old
    /// frame cuts keeps square corners.
    /// `WebContentContainerViewController` masks the surface to them while
    /// the window moves into or out of full screen.
    func pageShapes(in view: NSView, keptTo drawn: [ObjectIdentifier: CGRect]) -> [CGPath] {
        guard let window = view.window, window === container?.window else { return [] }
        let windowHeight = window.frame.height
        return shownPages().compactMap { page in
            var clip = page.hosting.clip
            var corners = page.hosting
            if let drawn = drawn[page.key] {
                let kept = clip.intersection(drawn)
                if kept.minX > clip.minX + 0.5 { corners.topLeft = 0; corners.bottomLeft = 0 }
                if kept.maxX < clip.maxX - 0.5 { corners.topRight = 0; corners.bottomRight = 0 }
                if kept.minY > clip.minY + 0.5 { corners.topLeft = 0; corners.topRight = 0 }
                if kept.maxY < clip.maxY - 0.5 { corners.bottomLeft = 0; corners.bottomRight = 0 }
                clip = kept
            }
            guard !clip.isNull, !clip.isEmpty else { return nil }
            // Back from the window's top left.
            let rect = CGRect(x: clip.minX, y: windowHeight - clip.maxY,
                              width: clip.width, height: clip.height)
            return Self.roundedPath(view.convert(rect, from: nil), corners: corners,
                                    flipped: view.isFlipped)
        }
    }

    /// Every mounted web view the surface draws that shows, keyed by its
    /// address, with its hosting (`hosting(of:)`).
    private func shownPages() -> [(key: ObjectIdentifier, hosting: Hosting)] {
        guard let container, let browserState, let window = container.window else { return [] }
        let windowHeight = window.frame.height
        return mountedWebViews(in: window, container: container, browserState: browserState)
            .compactMap { item in
                let hosting = Self.hosting(of: item.webView, zOrder: 0, below: item.root,
                                           windowHeight: windowHeight)
                guard !hosting.clip.isEmpty else { return nil }
                return (ObjectIdentifier(item.address), hosting)
            }
    }

    /// `rect` with `corners`' radii at its on-screen corners: its top is
    /// `minY` when `flipped`, `maxY` otherwise.
    static func roundedPath(_ rect: CGRect, corners: Hosting, flipped: Bool) -> CGPath {
        let top = flipped ? rect.minY : rect.maxY
        let bottom = flipped ? rect.maxY : rect.minY
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + corners.topLeft, y: top))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: top),
                    tangent2End: CGPoint(x: rect.maxX, y: bottom), radius: corners.topRight)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: bottom),
                    tangent2End: CGPoint(x: rect.minX, y: bottom), radius: corners.bottomRight)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: bottom),
                    tangent2End: CGPoint(x: rect.minX, y: top), radius: corners.bottomLeft)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: top),
                    tangent2End: CGPoint(x: rect.maxX, y: top), radius: corners.topLeft)
        path.closeSubpath()
        return path
    }

    /// A web view the surface draws and the view its stacking order counts
    /// from.
    private typealias MountedWebView = (address: NSObject, webView: NSView, root: NSView, ancestry: [NSView])

    /// The web views mounted in `window` below `container`, or below the
    /// overlay holding the surface's view, back to front.
    private func mountedWebViews(in window: NSWindow, container: NSView,
                                 browserState: BrowserState) -> [MountedWebView] {
        // Controllers supply the pages they host, including split panes and
        // embedded chat. Reading every background wrapper's nativeView here
        // makes each run-loop pass scale with the entire Space's tab count.
        let tabs = hostedTabs()
        var wrappers = tabs.compactMap(\.webContentWrapper)
        if let placeholder = browserState.placeholderWrapper {
            wrappers.append(placeholder)
        }
        // A web view is addressed by its wrapper. Docked DevTools has none and
        // is addressed by its web view, the view Chromium handed over.
        var addresses = wrappers.map { (address: $0 as NSObject, webView: $0.nativeView) }
        addresses += tabs.compactMap(\.devToolsView)
            .map { (address: $0 as NSObject, webView: Optional($0)) }
        var seen = Set<ObjectIdentifier>()
        addresses = addresses.filter { seen.insert(ObjectIdentifier($0.address)).inserted }
        var roots = [container]
        if let overlay = surfaceView?.superview, overlay !== container {
            roots.append(overlay)
        }
        return roots.flatMap { root in
            addresses
                .compactMap { item -> MountedWebView? in
                    guard let webView = item.webView, webView.window === window,
                          !WebContentHostView.isRemotelyPresented(webView),
                          let ancestry = Self.ancestry(of: webView, below: root) else { return nil }
                    return (item.address, webView, root, ancestry)
                }
                .sorted { Self.isDrawnBefore($0.ancestry, $1.ancestry, below: root) }
        }
    }

    /// The views from `container`'s subview down to `view`, or nil when
    /// `view` is not below it. Follows superviews only: reading `subviews`
    /// at every level, every pass, was the pass's largest cost.
    private static func ancestry(of view: NSView, below container: NSView) -> [NSView]? {
        var ancestry = [view]
        var child = view
        while let parent = child.superview {
            if parent === container {
                return ancestry.reversed()
            }
            ancestry.append(parent)
            child = parent
        }
        return nil
    }

    /// Whether AppKit draws the view ending `a` before the one ending `b`:
    /// an ancestor before its descendants, and otherwise, under their nearest
    /// common ancestor, the branch at the lower subview index first.
    private static func isDrawnBefore(_ a: [NSView], _ b: [NSView], below container: NSView) -> Bool {
        let shared = zip(a, b).prefix { $0 === $1 }.count
        guard shared < a.count, shared < b.count else { return a.count < b.count }
        let subviews = (shared == 0 ? container : a[shared - 1]).subviews
        guard let indexA = subviews.firstIndex(where: { $0 === a[shared] }),
              let indexB = subviews.firstIndex(where: { $0 === b[shared] }) else { return false }
        return indexA < indexB
    }

    /// Where `webView` is in the window and the part of it that its clipping
    /// ancestors below `container`, and `container`, whose bounds the surface
    /// draws in, leave visible (`clippingRect(of:)`). Also the radii AppKit
    /// gives that part's corners: at each corner, the largest corner radius
    /// among those ancestors whose own corner it reaches. The surface rounds
    /// that part, not the whole web view (cc rounds a layer's bounds cut to
    /// its clip rect), so a page overrunning its host keeps the host's
    /// corners. A corner that reaches none stays square: one next to docked
    /// DevTools, the top of a page under the address bar.
    private static func hosting(of webView: NSView, zOrder: Int, below container: NSView,
                                windowHeight: CGFloat) -> Hosting {
        var hosting = Hosting(zOrder: zOrder)
        let frame = webView.convert(webView.bounds, to: nil)
        var visible = frame.intersection(clippingRect(of: container))
        var clips: [(view: NSView, rect: CGRect)] = []
        var ancestor = webView.superview
        while let clip = ancestor, clip !== container {
            ancestor = clip.superview
            guard clip.layer?.masksToBounds == true else {
                continue
            }
            let clipping = clippingRect(of: clip)
            visible = visible.intersection(clipping)
            clips.append((clip, clipping))
        }
        // Corners the page shares with the agent operating mask: the mask
        // fills the clipping view that hosts it, so they are the corners
        // the page reaches on that view.
        var maskTopLeft = false, maskTopRight = false
        var maskBottomLeft = false, maskBottomRight = false
        for (clip, clipping) in clips where !visible.isEmpty {
            guard let layer = clip.layer, layer.cornerRadius > 0 else {
                continue
            }
            let hostsAgentMask = clip.subviews.contains { $0 is EdgeFogOverlayView }
            let rect = clip.convert(visible, from: nil)
            let bounds = clip.convert(clipping, from: nil)
            let atMinX = abs(rect.minX - bounds.minX) < 0.5
            let atMaxX = abs(rect.maxX - bounds.maxX) < 0.5
            let atMinY = abs(rect.minY - bounds.minY) < 0.5
            let atMaxY = abs(rect.maxY - bounds.maxY) < 0.5
            func radius(_ reaches: Bool, _ corner: CACornerMask) -> CGFloat {
                reaches && layer.maskedCorners.contains(corner) ? layer.cornerRadius : 0
            }
            let minXMinY = radius(atMinX && atMinY, .layerMinXMinYCorner)
            let maxXMinY = radius(atMaxX && atMinY, .layerMaxXMinYCorner)
            let minXMaxY = radius(atMinX && atMaxY, .layerMinXMaxYCorner)
            let maxXMaxY = radius(atMaxX && atMaxY, .layerMaxXMaxYCorner)
            // A layer's corners follow its view's coordinates (AppKit flips a
            // flipped view's layer), so minY is the top only when flipped.
            let flipped = clip.isFlipped
            hosting.topLeft = max(hosting.topLeft, flipped ? minXMinY : minXMaxY)
            hosting.topRight = max(hosting.topRight, flipped ? maxXMinY : maxXMaxY)
            hosting.bottomLeft = max(hosting.bottomLeft, flipped ? minXMaxY : minXMinY)
            hosting.bottomRight = max(hosting.bottomRight, flipped ? maxXMaxY : maxXMinY)
            if hostsAgentMask {
                let (top, bottom) = flipped ? (atMinY, atMaxY) : (atMaxY, atMinY)
                maskTopLeft = maskTopLeft || (atMinX && top)
                maskTopRight = maskTopRight || (atMaxX && top)
                maskBottomLeft = maskBottomLeft || (atMinX && bottom)
                maskBottomRight = maskBottomRight || (atMaxX && bottom)
            }
        }
        // Only a rounded corner: a square one (fullscreen, under the address
        // bar) has no arc to seam.
        func outset(_ radius: CGFloat, _ shared: Bool) -> CGFloat {
            shared && radius > 0 ? radius + agentMaskCornerOutset : radius
        }
        hosting.topLeft = outset(hosting.topLeft, maskTopLeft)
        hosting.topRight = outset(hosting.topRight, maskTopRight)
        hosting.bottomLeft = outset(hosting.bottomLeft, maskBottomLeft)
        hosting.bottomRight = outset(hosting.bottomRight, maskBottomRight)
        // As -[RenderWidgetHostViewCocoa sendViewBoundsInWindowToHost] reports
        // a view's bounds: window coordinates flipped by the window's height.
        func fromTop(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: windowHeight - rect.maxY, width: rect.width, height: rect.height)
        }
        hosting.frame = fromTop(frame)
        hosting.clip = visible.isEmpty ? .zero : fromTop(visible)
        return hosting
    }

    /// The rect in the window that `view` clips a page to. The extension
    /// side panel slides by Core Animation: the views around the page take
    /// their end frame at once and only their layers move, while the page's
    /// card follows the page / AI Chat split frame by frame, laid out for
    /// the next display (a frame ahead of the layers' presented state). On
    /// screen the card stays inside them, so mid-slide such a view clips to
    /// the wider of its frame and its layer's presented width, leaving the
    /// card to bound the page. The slide moves no left edge and changes no
    /// height.
    private static func clippingRect(of view: NSView) -> CGRect {
        var rect = view.convert(view.bounds, to: nil)
        if let layer = view.layer, layer.animationKeys() != nil,
           let presented = layer.presentation() {
            rect.size.width += max(0, presented.bounds.width - layer.bounds.width)
        }
        return rect
    }
}
