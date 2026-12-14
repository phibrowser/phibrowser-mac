// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// The bottom bar buttons the user can hide.
enum SidebarBottomBarItem: Hashable {
    case profile
    case downloads
    case memory
    case feedback
    case chat

    var visibilitySetting: PhiPreferences.GeneralSettings {
        switch self {
        case .profile: return .sidebarBottomBarShowsProfile
        case .downloads: return .sidebarBottomBarShowsDownloads
        case .memory: return .sidebarBottomBarShowsMemory
        case .feedback: return .sidebarBottomBarShowsFeedback
        case .chat: return .sidebarBottomBarShowsChat
        }
    }
}

struct SidebarBottomBarItemFrames: PreferenceKey {
    static let coordinateSpace = "sidebarBottomBar"
    static var defaultValue: [SidebarBottomBarItem: CGRect] = [:]

    static func reduce(value: inout [SidebarBottomBarItem: CGRect],
                       nextValue: () -> [SidebarBottomBarItem: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// Reports the button's frame for dragging it out of the window, and
    /// leaves its slot empty while the drag image is away.
    func sidebarBottomBarItem(_ item: SidebarBottomBarItem, draggedItem: SidebarBottomBarItem?) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(
                key: SidebarBottomBarItemFrames.self,
                value: [item: proxy.frame(in: .named(SidebarBottomBarItemFrames.coordinateSpace))]
            )
        })
        .opacity(draggedItem == item ? 0 : 1)
    }
}

/// Hides a bottom bar button when it is dragged out of the window, like a
/// Finder toolbar item. Dropped inside the window, the button flies back.
@MainActor
final class SidebarBottomBarItemDragOut {
    private static let dragThreshold: CGFloat = 4

    private let state: SidebarBottomBarState
    private weak var hostingView: NSView?
    private var monitor: Any?

    init(state: SidebarBottomBarState, hostingView: NSView) {
        self.state = state
        self.hostingView = hostingView
    }

    func setEnabled(_ enabled: Bool) {
        if enabled, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self else { return event }
                return self.handleMouseDown(event)
            }
        } else if !enabled, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let hostingView, let window = hostingView.window, event.window === window,
              !event.modifierFlags.contains(.control),
              let item = item(at: event.locationInWindow, in: window),
              let dragEvent = waitForDragStart(from: event, in: window) else { return event }
        drag(item, mouseDown: event, firstDrag: dragEvent, in: window)
        return nil
    }

    private func item(at locationInWindow: NSPoint, in window: NSWindow) -> SidebarBottomBarItem? {
        guard let hostingView, !hostingView.isHiddenOrHasHiddenAncestor,
              let contentView = window.contentView,
              let hit = contentView.hitTest(contentView.superview?.convert(locationInWindow, from: nil)
                                            ?? locationInWindow),
              hit.isDescendant(of: hostingView) else { return nil }
        let point = hostingView.convert(locationInWindow, from: nil)
        return state.itemFrames.first { $0.value.contains(point) }?.key
    }

    /// Holds the mouse-down until the pointer moves far enough to drag. A
    /// mouse-up stays queued, so the button still receives the whole click.
    private func waitForDragStart(from mouseDown: NSEvent, in window: NSWindow) -> NSEvent? {
        let start = mouseDown.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                          inMode: .eventTracking, dequeue: false),
              next.type == .leftMouseDragged {
            _ = window.nextEvent(matching: .leftMouseDragged)
            let location = next.locationInWindow
            if hypot(location.x - start.x, location.y - start.y) >= Self.dragThreshold {
                return next
            }
        }
        return nil
    }

    private func drag(_ item: SidebarBottomBarItem, mouseDown: NSEvent, firstDrag: NSEvent, in window: NSWindow) {
        guard let hostingView, let frame = state.itemFrames[item],
              let snapshot = hostingView.bitmapImageRepForCachingDisplay(in: frame) else { return }
        hostingView.cacheDisplay(in: frame, to: snapshot)

        let homeFrame = window.convertToScreen(hostingView.convert(frame, to: nil))
        let grabPoint = window.convertPoint(toScreen: mouseDown.locationInWindow)
        let grabOffset = NSPoint(x: grabPoint.x - homeFrame.minX, y: grabPoint.y - homeFrame.minY)
        let ghost = SidebarBottomBarDragGhost(snapshot: snapshot, frame: homeFrame)
        state.draggedItem = item
        ghost.orderFront(nil)

        var isOutside = false
        var location = grabPoint
        var event: NSEvent? = firstDrag
        while let current = event {
            location = window.convertPoint(toScreen: current.locationInWindow)
            ghost.setFrameOrigin(NSPoint(x: location.x - grabOffset.x, y: location.y - grabOffset.y))
            isOutside = !window.frame.contains(location)
            (isOutside ? NSCursor.disappearingItem : NSCursor.arrow).set()
            if current.type == .leftMouseUp { break }
            event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp])
        }
        NSCursor.arrow.set()

        if isOutside {
            AppLogInfo("[SidebarBottomBar] Hide \(item) by dragging it out of the window")
            UserDefaults.standard.set(false, forKey: item.visibilitySetting.rawValue)
            state.draggedItem = nil
            ghost.orderOut(nil)
            NSAnimationEffect.poof.show(centeredAt: location, size: .zero)
        } else {
            ghost.flyBack(to: homeFrame) { [weak state] in
                state?.draggedItem = nil
            }
        }
    }
}

/// Carries a button's snapshot beyond the window while it is dragged.
private final class SidebarBottomBarDragGhost: NSPanel {
    private static let draggingAlpha: CGFloat = 0.8

    init(snapshot: NSBitmapImageRep, frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        level = .popUpMenu
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllSpaces]
        alphaValue = Self.draggingAlpha

        let image = NSImage(size: frame.size)
        image.addRepresentation(snapshot)
        let imageView = NSImageView(image: image)
        imageView.imageScaling = .scaleAxesIndependently
        contentView = imageView
    }

    func flyBack(to frame: NSRect, completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(frame, display: true)
            animator().alphaValue = 1
        }, completionHandler: {
            completion()
            self.orderOut(nil)
        })
    }
}
