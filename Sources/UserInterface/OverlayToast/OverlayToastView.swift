// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import SwiftUI

struct OverlayToastView: View {
    let toast: OverlayToastItem
    var toastCenter: OverlayToastCenter = .shared
    var usesWindowShadow = false

    private let cornerRadius: CGFloat = 10
    // Keep the shortcut beside its instruction when the action also needs space.
    private var maxWidth: CGFloat {
        toast.messageKeycap != nil && toast.action != nil ? 640 : 360
    }
    @State private var naturalContentWidth: CGFloat = 0
    @Environment(\.colorScheme) private var inheritedColorScheme

    var body: some View {
        toastBody
            .environment(\.colorScheme, toast.colorScheme ?? inheritedColorScheme)
    }

    @ViewBuilder
    private var toastBody: some View {
        if let action = toast.action, action.usesWholeToast {
            Button {
                action.handler()
                toastCenter.dismiss(id: toast.id)
            } label: {
                toastSurface
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(action.title))
            .accessibilityIdentifier("overlayToast.action")
        } else {
            toastSurface
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("overlayToast.container")
        }
    }

    @ViewBuilder
    private var toastSurface: some View {
        let surface = ZStack(alignment: .leading) {
            naturalWidthProbe
            toastContent
                .frame(width: preferredContentWidth, alignment: .leading)
        }
        .onPreferenceChange(OverlayToastNaturalWidthKey.self) { width in
            naturalContentWidth = width
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .overlayToastBackground(cornerRadius: cornerRadius, colorScheme: toast.colorScheme)
        .contentShape(Rectangle())

        if usesWindowShadow {
            surface
        } else {
            surface
                .shadow(color: Color.black.opacity(0.15), radius: 20, x: 0, y: 10)
                .shadow(color: Color.black.opacity(0.1), radius: 1, x: 0, y: 0)
        }
    }

    private var toastContent: some View {
        HStack(alignment: .center, spacing: 12) {
            toastText
            if !toast.shareURLs.isEmpty {
                OverlayToastShareButton(urls: toast.shareURLs, toastID: toast.id, toastCenter: toastCenter)
                    .fixedSize()
            }

            if let secondaryAction = toast.secondaryAction {
                OverlayToastBorderedActionButton(action: secondaryAction, toastID: toast.id, toastCenter: toastCenter, colorScheme: toast.colorScheme)
                    .fixedSize()
            }

            if let action = toast.action, !action.usesWholeToast {
                if action.isBordered {
                    OverlayToastBorderedActionButton(action: action, toastID: toast.id, toastCenter: toastCenter, colorScheme: toast.colorScheme)
                        .fixedSize()
                } else {
                    Button {
                        action.handler()
                        OverlayToastCenter.shared.dismiss(id: toast.id)
                    } label: {
                        Text(action.title)
                            .font(.system(size: 12, weight: .semibold))
                            .overlayToastPrimaryStyle()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("overlayToast.action")
                }
            }
        }
    }

    private var toastText: some View {
        VStack(alignment: .leading, spacing: contentSpacing) {
            if let titleText {
                Text(titleText)
                    .font(.system(size: 13, weight: .medium))
                    .overlayToastPrimaryStyle()
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("overlayToast.title")
            }

            if let messageText {
                if titleText == nil {
                    styledMessage(messageText)
                        .font(.system(size: 13, weight: .regular))
                        .overlayToastPrimaryStyle()
                        .lineLimit(toast.messageKeycap != nil && toast.action != nil ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("overlayToast.message")
                } else {
                    styledMessage(messageText)
                        .font(.system(size: 12))
                        .overlayToastSecondaryStyle()
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("overlayToast.message")
                }
            }
        }
    }

    @ViewBuilder
    private func styledMessage(_ message: String) -> some View {
        if let keycap = toast.messageKeycap, !keycap.isEmpty,
           let range = message.range(of: keycap, options: toast.action == nil ? [] : .backwards) {
            let instruction = HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(String(message[..<range.lowerBound]))
                Text(keycap)
                    .monospaced()
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.gray.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                    .fixedSize()
                Text(String(message[range.upperBound...]))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(message))

            if toast.action != nil {
                // Let very long translations wrap as a single sentence so
                // the key stays in reading order.
                ViewThatFits(in: .horizontal) {
                    instruction.fixedSize(horizontal: true, vertical: false)
                    Text(message)
                }
            } else {
                instruction
            }
        } else {
            Text(message)
        }
    }

    private var naturalWidthProbe: some View {
        toastContent
            .fixedSize(horizontal: true, vertical: true)
            .hidden()
            .accessibilityHidden(true)
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: OverlayToastNaturalWidthKey.self,
                        value: geometry.size.width
                    )
                }
            )
            .frame(width: 0, height: 0)
    }

    private var preferredContentWidth: CGFloat {
        guard naturalContentWidth > 0 else {
            return maxWidth
        }
        return min(ceil(naturalContentWidth), maxWidth)
    }

    private var titleText: String? {
        let title = toast.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    private var messageText: String? {
        guard let message = toast.message?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty
        else {
            return nil
        }
        return message
    }

    private var contentSpacing: CGFloat {
        titleText == nil || messageText == nil ? 0 : 4
    }
}

/// HTML fullscreen lifts the page above the window's toast container. Keep
/// its origin and exit instruction at Chromium's security-surface level.
final class ContentFullscreenHintPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func present(over window: NSWindow, message: String, keycap: String,
                        defaults: UserDefaults = .standard) -> (() -> Void)? {
        let preference = PhiPreferences.GeneralSettings.suppressContentFullscreenExitHint
        guard !preference.loadValue(from: defaults) else { return {} }
        guard window.isVisible, !window.isMiniaturized else { return nil }

        let panel = ContentFullscreenHintPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                               backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isMovable = false
        panel.appearance = window.effectiveAppearance
        let action = OverlayToastAction(title: OverlayToastCenter.fullscreenHintOptOutTitle,
                                        isBordered: true) { [weak panel] in
            defaults.set(true, forKey: preference.rawValue)
            panel?.dismissHint()
        }
        let toast = OverlayToastItem(id: UUID(), title: "", message: message, duration: .infinity,
                                     placement: .topCenter, action: action, messageKeycap: keycap)
        // The panel fits the toast exactly, so only AppKit can draw outside its bounds.
        panel.hasShadow = true
        let host = NSHostingView(rootView: OverlayToastView(toast: toast, usesWindowShadow: true))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        window.addChildWindow(panel, ordered: .above)
        // Attaching a child adopts the parent's level.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        panel.reposition()
        for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification] {
            NotificationCenter.default.addObserver(panel, selector: #selector(reposition(_:)),
                                                   name: name, object: window)
        }
        panel.orderFront(nil)
        NSAccessibility.post(element: host, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        return { panel.dismissHint() }
    }

    @objc private func reposition(_ notification: Notification? = nil) {
        guard let parent else { return }
        setFrameTopLeftPoint(NSPoint(x: round(parent.frame.midX - frame.width / 2),
                                     y: parent.frame.maxY - 45))
    }

    private func dismissHint() {
        NotificationCenter.default.removeObserver(self)
        parent?.removeChildWindow(self)
        orderOut(nil)
    }
}

private struct OverlayToastNaturalWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct OverlayToastBorderedActionButton: NSViewRepresentable {
    let action: OverlayToastAction
    let toastID: UUID
    let toastCenter: OverlayToastCenter
    let colorScheme: ColorScheme?

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action, toastID: toastID, toastCenter: toastCenter)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: action.title, target: context.coordinator,
                              action: #selector(Coordinator.performAction(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityIdentifier("overlayToast.action")
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        nsView.title = action.title
        nsView.appearance = colorScheme?.overlayToastAppearance
        context.coordinator.action = action
        context.coordinator.toastID = toastID
    }

    final class Coordinator: NSObject {
        var action: OverlayToastAction
        var toastID: UUID
        let toastCenter: OverlayToastCenter

        init(action: OverlayToastAction, toastID: UUID, toastCenter: OverlayToastCenter) {
            self.action = action
            self.toastID = toastID
            self.toastCenter = toastCenter
        }

        @MainActor @objc func performAction(_ sender: NSButton) {
            action.handler()
            toastCenter.dismiss(id: toastID)
        }
    }
}

private struct OverlayToastShareButton: NSViewRepresentable {
    let urls: [URL]
    let toastID: UUID
    let toastCenter: OverlayToastCenter

    func makeCoordinator() -> Coordinator {
        Coordinator(urls: urls, toastID: toastID, toastCenter: toastCenter)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            title: NSLocalizedString(
                "browser.highlightLink.shareButton",
                value: "Share",
                comment: "Highlight link copy confirmation - Button that opens the system sharing menu for the copied link"
            ),
            target: context.coordinator,
            action: #selector(Coordinator.share(_:))
        )
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityIdentifier("overlayToast.shareButton")
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.urls = urls
        context.coordinator.toastID = toastID
    }

    final class Coordinator: NSObject {
        var urls: [URL]
        var toastID: UUID
        let toastCenter: OverlayToastCenter

        init(urls: [URL], toastID: UUID, toastCenter: OverlayToastCenter) {
            self.urls = urls
            self.toastID = toastID
            self.toastCenter = toastCenter
        }

        @MainActor @objc func share(_ sender: NSButton) {
            guard sender.window != nil else { return }
            let id = toastID
            toastCenter.pauseDismissal(id: id)
            defer { toastCenter.dismiss(id: id) }

            let menu = PageSharingPresenter.shareMenu(for: urls)
            let point = NSPoint(x: sender.bounds.minX, y: sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY)
            menu.popUp(positioning: nil, at: point, in: sender)
        }
    }
}

private extension ColorScheme {
    var overlayToastAppearance: NSAppearance? {
        NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }
}

private struct OverlayToastLegacyBackgroundView: NSViewRepresentable {
    let colorScheme: ColorScheme?

    func makeNSView(context: Context) -> NSView {
        let view = ColoredVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .withinWindow
        view.appearance = colorScheme?.overlayToastAppearance
        view.backgroundColor = colorScheme == .dark ? .black : .white
        view.colorAlphaComponent = 0.5
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private extension View {
    @ViewBuilder
    func overlayToastBackground(cornerRadius: CGFloat, colorScheme: ColorScheme?) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self
                .background(OverlayToastLegacyBackgroundView(colorScheme: colorScheme))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .stroke(Color.white.opacity(0.2), lineWidth: 0.5)
                )
        }
    }

    @ViewBuilder
    func overlayToastPrimaryStyle() -> some View {
        if #available(macOS 26.0, *) {
            self.foregroundStyle(.primary)
        } else {
            self.foregroundColor(Color.phiPrimary.opacity(0.85))
        }
    }

    @ViewBuilder
    func overlayToastSecondaryStyle() -> some View {
        if #available(macOS 26.0, *) {
            self.foregroundStyle(.secondary)
        } else {
            self.foregroundColor(Color.phiPrimary.opacity(0.5))
        }
    }
}

#if DEBUG
struct OverlayToastView_Previews: PreviewProvider {
    static var previews: some View {
        ZStack {
            Color.gray.opacity(0.2)
            OverlayToastView(
                toast: OverlayToastItem(
                    id: UUID(),
                    title: "Bookmark saved",
                    message: "The current page was added to Favorites.",
                    duration: 3,
                    placement: .topCenter
                )
            )
        }
        .frame(width: 600, height: 220)
    }
}
#endif
