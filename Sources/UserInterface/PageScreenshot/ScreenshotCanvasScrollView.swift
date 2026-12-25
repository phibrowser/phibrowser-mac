// Adapted from ItsPaint (MIT), copyright (c) 2026 Josh Lin.
// Upstream: cc47015de6b82c599190a6efd994adfc6263abc6.
// See Resources/ThirdParty/ItsPaint-LICENSE.txt for the complete license.

import AppKit
import SwiftUI


/// Hosts the AppKit canvas inside a scroll view.
///
/// The scroll view is the single vertical *and* horizontal scroll owner for
/// this region. Nothing inside the canvas area scrolls independently — a nested
/// scroller here would steal wheel events mid-stroke.
struct ScreenshotCanvasScrollView: NSViewRepresentable {
    @Bindable var model: ScreenshotEditorModel
    var export: (ScreenshotExportFormat) -> Void = { _ in }

    func makeNSView(context: Context) -> ScreenshotEditorViewport {
        let canvas = ScreenshotCanvasView()
        canvas.model = model
        canvas.zoom = model.zoom

        let scrollView = ViewportScrollView()
        // The viewport changes without any observable state changing — a window
        // resize, the rail moving edge — and the fit has to follow it or the
        // artwork ends up behind a scrollbar on a window that could show it all.
        scrollView.onViewportChange = { [weak scrollView] in
            guard let scrollView, let canvas = scrollView.documentView as? ScreenshotCanvasView else { return }
            fitToViewport(scrollView, canvas: canvas)
        }
        scrollView.contentView = CentringClipView()
        scrollView.documentView = canvas
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = false
        scrollView.drawsBackground = true
        // The well the artwork sits on. A distinct, recessive tone is what
        // makes the canvas edge legible without drawing a border around it.
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.scrollerStyle = .overlay
        return ScreenshotEditorViewport(scrollView: scrollView, model: model, export: export)
    }

    func updateNSView(_ viewport: ScreenshotEditorViewport, context: Context) {
        let scrollView = viewport.scrollView
        guard let canvas = scrollView.documentView as? ScreenshotCanvasView else { return }
        canvas.model = model
        canvas.zoom = model.zoom
        model.prepareForCommand = { [weak canvas] in canvas?.prepareForCommand() }

        // Observe committed and in-progress object changes without compositing source pixels.
        canvas.repaintIfChanged(revision: model.revision)
        canvas.invalidateCanvasSize()
        fitToViewport(scrollView, canvas: canvas)
        viewport.updatePresentation()
    }

    /// Recompute from the current viewport so fitting responds to both increases
    /// and decreases in available space after layout.
    private func fitToViewport(_ scrollView: NSScrollView, canvas: ScreenshotCanvasView) {
        guard model.fitZoom(in: scrollView.contentView.bounds.size) else { return }
        canvas.zoom = model.zoom
        canvas.invalidateCanvasSize()
    }
}

/// A scroll view that reports when its viewport changes size.
///
/// `updateNSView` only runs when observable state changes, and a window resize
/// changes none — so without this the shrink-to-fit would run once at open and
/// then never again.
private final class ViewportScrollView: NSScrollView {
    var onViewportChange: (() -> Void)?

    /// Pinch-to-zoom arrives here, not at the document view — `NSScrollView`
    /// is the responder AppKit offers magnification to, and it swallows the
    /// event when its own magnification is turned off.
    override func magnify(with event: NSEvent) {
        guard let canvas = documentView as? ScreenshotCanvasView else {
            return super.magnify(with: event)
        }
        canvas.zoomFromGesture(by: 1 + event.magnification, atWindowPoint: event.locationInWindow)
    }

    /// Same for ⌘-scroll, so the two gestures cannot diverge.
    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command),
              let canvas = documentView as? ScreenshotCanvasView
        else { return super.scrollWheel(with: event) }

        let step = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY * 0.006
            : event.scrollingDeltaY * 0.04
        canvas.zoomFromGesture(by: 1 + step, atWindowPoint: event.locationInWindow)
    }

    private var lastViewport: NSSize = .zero

    override func layout() {
        super.layout()
        let size = contentView.bounds.size
        guard size != lastViewport else { return }
        lastViewport = size
        // Reported *after* the layout pass, never during it. Changing observed
        // state here makes SwiftUI rebuild this very view tree while AppKit is
        // still walking it, and AppKit then messages a view it has already
        // released — a segfault inside `isFlipped`, nowhere near the cause.
        DispatchQueue.main.async { [weak self] in self?.onViewportChange?() }
    }
}

/// Keeps the artwork centred while it is smaller than the viewport.
///
/// Done by constraining the clip view's bounds rather than by repositioning the
/// document view. Moving the document view fights AppKit — the scroll machinery
/// recomputes that origin, so the canvas snaps back to the top-left and the
/// centring silently does nothing. `constrainBoundsRect` is the supported hook
/// and it also keeps scrolling, magnifying and live resize correct.
private final class CentringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        let content = document.frame.size

        if content.width < rect.width {
            rect.origin.x = ((content.width - rect.width) / 2).rounded(.down)
        }
        if content.height < rect.height {
            rect.origin.y = ((content.height - rect.height) / 2).rounded(.down)
        }
        return rect
    }
}
