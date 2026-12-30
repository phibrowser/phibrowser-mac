// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// Items the user can rearrange. `allCases` is their default order.
protocol ArrangeableItem: RawRepresentable, CaseIterable, Equatable where RawValue == String, AllCases == [Self] {}

extension ArrangeableItem {
    /// Items missing from the stored order, such as ones added later, take
    /// their place after their predecessor in the default order.
    static func order(from storedValue: String) -> [Self] {
        var order: [Self] = []
        for item in storedValue.split(separator: ",").compactMap({ Self(rawValue: String($0)) })
        where !order.contains(item) {
            order.append(item)
        }
        for (index, item) in allCases.enumerated() where !order.contains(item) {
            let predecessor = allCases[..<index].last { order.contains($0) }
            let position = predecessor.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            order.insert(item, at: position)
        }
        return order
    }

    static func storedValue(of order: [Self]) -> String {
        order.map(\.rawValue).joined(separator: ",")
    }
}

/// The bottom bar's items, in their default order. The spacer splits the
/// buttons kept at the window's edge from those beside the page.
enum SidebarBottomBarItem: String, ArrangeableItem {
    case profile
    case library
    case archive
    case downloads
    case memory
    case cardEntry
    case spacer
    case feedback
    case chat

    /// The setting that hides the item; nil for items the user cannot hide.
    var visibilitySetting: PhiPreferences.GeneralSettings? {
        switch self {
        case .profile: return .sidebarBottomBarShowsProfile
        case .library: return .sidebarBottomBarShowsLibrary
        case .archive: return .sidebarBottomBarShowsArchive
        case .downloads: return .sidebarBottomBarShowsDownloads
        case .memory: return .sidebarBottomBarShowsMemory
        case .feedback: return .sidebarBottomBarShowsFeedback
        case .chat: return .sidebarBottomBarShowsChat
        case .cardEntry, .spacer: return nil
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
    /// Reports the item's frame for dragging, and leaves its slot empty while
    /// the drag image is away.
    func sidebarBottomBarItem(_ item: SidebarBottomBarItem, draggedItem: SidebarBottomBarItem?) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(
                key: SidebarBottomBarItemFrames.self,
                value: [item: proxy.frame(in: .named(SidebarBottomBarItemFrames.coordinateSpace))]
            )
        })
        .opacity(draggedItem == item ? 0 : 1)
        .background {
            // The spacer's blank area still moves the window; only its grip opts out.
            if item != .spacer { WindowDragExclusion() }
        }
    }
}

/// Keeps a press on the content from moving the window. The window server
/// moves the window by its background on its own, so handling the mouse-down
/// cannot stop it, and before macOS 27 SwiftUI controls count as background.
private struct WindowDragExclusion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ExclusionView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ExclusionView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
    }
}

/// The spacer's grip, shown on hover and while items are dragged. Only the
/// grip starts a drag, so the rest of the spacer still moves the window. A
/// zero-length spacer's grip spans the gaps on both sides.
struct SidebarBottomBarSpacerHandle: View {
    static let grabWidth: CGFloat = 8

    let isArranging: Bool

    @State private var isHovering = false

    var body: some View {
        Capsule()
            .themedForeground(.textPrimary)
            .frame(width: 2, height: 12)
            .opacity(isHovering ? 0.45 : isArranging ? 0.2 : 0)
            .frame(width: Self.grabWidth, height: SidebarBottomBarState.singleRowHeight)
            .background(WindowDragExclusion())
            .contentShape(Rectangle())
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
            .accessibilityHidden(true)
    }
}

struct SidebarBottomBarArrangeTip: View {
    var body: some View {
        Text(NSLocalizedString("sidebar.bottomBar.arrangeTip",
                               value: "Drag buttons to rearrange them, or drag them off the bar to remove them.",
                               comment: "Sidebar bottom bar - One-time popover explaining that its buttons can be dragged to change their order or dragged off the bar to remove them"))
            .font(.system(size: 12))
            .themedForeground(.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 220, alignment: .leading)
            .padding(12)
    }
}

/// Drags bottom bar items like Finder toolbar items: a drop on the bar
/// moves the item there, and a drop off the bar hides it.
@MainActor
final class SidebarBottomBarItemDrag {
    private enum Drop: Equatable {
        case arrange
        case remove(PhiPreferences.GeneralSettings)
        case cancel
    }

    private static let dragThreshold: CGFloat = 4
    /// How far above and below the bar a drop still arranges the items.
    private static let arrangeSlop: CGFloat = 16

    private let state: SidebarBottomBarState
    private weak var hostingView: NSView?
    private var monitor: Any?
    /// Lets a fly-back that ends after the next drag began leave that drag alone.
    private var dragSession = 0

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
              let frame = state.itemFrames[item] else { return event }
        // A small slip inside a button is still a click. The spacer grip has no click action.
        let buttonBounds = item == .spacer ? NSRect.zero : hostingView.convert(frame, to: nil)
        guard let dragEvent = waitForDragStart(from: event, in: window, buttonBounds: buttonBounds) else {
            return event
        }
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
        // An item still flying back is invisible in its slot, so it has nothing to snapshot.
        let hits = state.itemFrames
            .filter { $0.key != state.draggedItem && grabRect(of: $0.key, in: $0.value).contains(point) }
            .map(\.key)
        return hits.first { $0 != .spacer } ?? hits.first
    }

    private func grabRect(of item: SidebarBottomBarItem, in frame: CGRect) -> CGRect {
        guard item == .spacer else { return frame }
        let width = SidebarBottomBarSpacerHandle.grabWidth
        return CGRect(x: frame.midX - width / 2, y: frame.minY, width: width, height: frame.height)
    }

    /// Holds the mouse-down until the pointer moves far enough to drag. For a
    /// click every later event stays queued: dequeuing a drag event before the
    /// button got its mouse-down lost SwiftUI button clicks on macOS 26.7.3.
    private func waitForDragStart(from mouseDown: NSEvent, in window: NSWindow, buttonBounds: NSRect) -> NSEvent? {
        let start = mouseDown.locationInWindow
        let firstEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                          inMode: .eventTracking, dequeue: false)
        guard firstEvent?.type == .leftMouseDragged else { return nil }
        // The queued drag event would end every wait at once, so follow the pointer instead.
        while window.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 1 / 120),
                               inMode: .eventTracking, dequeue: false) == nil {
            let location = window.mouseLocationOutsideOfEventStream
            if !buttonBounds.contains(location),
               hypot(location.x - start.x, location.y - start.y) >= Self.dragThreshold {
                return window.nextEvent(matching: .leftMouseDragged)
            }
        }
        return nil
    }

    private func drag(_ item: SidebarBottomBarItem, mouseDown: NSEvent, firstDrag: NSEvent, in window: NSWindow) {
        guard let hostingView, let frame = state.itemFrames[item] else { return }
        let grabFrame = grabRect(of: item, in: frame)
        guard let snapshot = hostingView.bitmapImageRepForCachingDisplay(in: grabFrame) else { return }
        hostingView.cacheDisplay(in: grabFrame, to: snapshot)

        let defaults = UserDefaults.standard
        let orderKey = PhiPreferences.GeneralSettings.sidebarBottomBarOrderKey
        let startOrder = SidebarBottomBarItem.order(from: defaults.string(forKey: orderKey) ?? "")
        let homeFrame = screenFrame(of: grabFrame, in: window)
        let grabPoint = window.convertPoint(toScreen: mouseDown.locationInWindow)
        let grabOffset = NSPoint(x: grabPoint.x - homeFrame.minX, y: grabPoint.y - homeFrame.minY)
        let ghost = SidebarBottomBarDragGhost(snapshot: snapshot, frame: homeFrame)
        dragSession += 1
        let session = dragSession
        state.draggedItem = item
        ghost.orderFront(nil)

        var drop = Drop.cancel
        var location = grabPoint
        var event: NSEvent? = firstDrag
        while let current = event {
            location = window.convertPoint(toScreen: current.locationInWindow)
            ghost.setFrameOrigin(NSPoint(x: location.x - grabOffset.x, y: location.y - grabOffset.y))
            drop = self.drop(of: item, at: location, in: window)
            if case .remove = drop {
                NSCursor.disappearingItem.set()
            } else {
                NSCursor.arrow.set()
            }
            setPreviewOrder(drop == .arrange
                            ? arrangedOrder(moving: item, to: location, from: startOrder, in: window)
                            : nil)
            if current.type == .leftMouseUp { break }
            event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp])
        }
        NSCursor.arrow.set()

        switch drop {
        case .remove(let setting):
            AppLogInfo("[SidebarBottomBar] Hide \(item) by dragging it off the bar")
            defaults.set(false, forKey: setting.rawValue)
            state.previewOrder = nil
            state.draggedItem = nil
            ghost.orderOut(nil)
            NSAnimationEffect.poof.show(centeredAt: location, size: .zero)
        case .arrange:
            let order = state.previewOrder ?? startOrder
            if order != startOrder {
                defaults.set(SidebarBottomBarItem.storedValue(of: order), forKey: orderKey)
            }
            // Lay out the final order before reading the item's new frame.
            hostingView.layoutSubtreeIfNeeded()
            let target = state.itemFrames[item].map { screenFrame(of: grabRect(of: item, in: $0), in: window) }
            ghost.flyBack(to: target ?? homeFrame) { [weak self] in
                self?.endDrag(session)
            }
        case .cancel:
            setPreviewOrder(nil)
            ghost.flyBack(to: homeFrame) { [weak self] in
                self?.endDrag(session)
            }
        }
    }

    private func endDrag(_ session: Int) {
        guard session == dragSession else { return }
        state.previewOrder = nil
        state.draggedItem = nil
    }

    private func drop(of item: SidebarBottomBarItem, at location: NSPoint, in window: NSWindow) -> Drop {
        guard let hostingView else { return .cancel }
        let barFrame = screenFrame(of: hostingView.bounds, in: window).insetBy(dx: 0, dy: -Self.arrangeSlop)
        guard !barFrame.contains(location) else { return .arrange }
        return item.visibilitySetting.map(Drop.remove) ?? .cancel
    }

    /// Places the item before the first shown item whose center lies past
    /// the pointer. Items that are not shown keep their places.
    private func arrangedOrder(moving item: SidebarBottomBarItem, to location: NSPoint,
                               from startOrder: [SidebarBottomBarItem], in window: NSWindow) -> [SidebarBottomBarItem] {
        guard let hostingView else { return startOrder }
        let x = hostingView.convert(window.convertPoint(fromScreen: location), from: nil).x
        let others = state.itemFrames.filter { $0.key != item }.sorted { $0.value.minX < $1.value.minX }
        let passed = others.filter { $0.value.midX < x }.count
        var shown = others.map(\.key)
        var index = passed
        if state.isMirrored {
            shown.reverse()
            index = shown.count - passed
        }

        var order = startOrder.filter { $0 != item }
        if index < shown.count, let next = order.firstIndex(of: shown[index]) {
            order.insert(item, at: next)
        } else if let last = shown.last, let previous = order.firstIndex(of: last) {
            order.insert(item, at: previous + 1)
        } else {
            order.append(item)
        }
        return order
    }

    private func setPreviewOrder(_ order: [SidebarBottomBarItem]?) {
        guard state.previewOrder != order else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            state.previewOrder = order
        }
    }

    private func screenFrame(of rect: CGRect, in window: NSWindow) -> NSRect {
        guard let hostingView else { return .zero }
        return window.convertToScreen(hostingView.convert(rect, to: nil))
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
