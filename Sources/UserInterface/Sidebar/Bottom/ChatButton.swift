// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import SwiftUI
import AppKit

// MARK: - SwiftUI ChatButton

/// Chat button that opens the AI Chat sidebar. It carries a mark while a
/// conversation holds something for the person (`ChatAttentionStore`).
struct ChatButton: View {
    let action: () -> Void
    /// Minimum width for contexts that reserve a fixed toolbar slot.
    var contentWidth: CGFloat? = nil
    var contentHeight: CGFloat? = nil
    var showsIcon = true

    private static var titleWidth: CGFloat {
        ceil((localizedTitle as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]
        ).width)
    }

    static var preferredContentWidth: CGFloat {
        titleWidth + Constants.iconSize + Constants.spacing + Constants.trailingPadding
    }

    static var titleOnlyContentWidth: CGFloat {
        titleWidth + 2 * Constants.trailingPadding
    }

    @State private var isHovering = false
    @ObservedObject private var attention = ChatAttentionStore.shared
    @Environment(\.phiAppearance) private var appearance
    
    // MARK: - Constants
    
    private enum Constants {
        /// Button background color.
        static let backgroundColor: ThemedColor = .themeColor
        /// Hover background color.
        static let hoveredBackgroundColor: ThemedColor = .themeColorOnHover
        /// Border color in dark appearance.
        static let borderColor = Color.white.opacity(0.4)
        /// Border width.
        static let borderWidth: CGFloat = 0
        /// Capsule corner radius.
        static let cornerRadius: CGFloat = 999
        /// Vertical padding.
        static let verticalPadding: CGFloat = 0
        /// Trailing padding.
        static let trailingPadding: CGFloat = 8
        /// Spacing between the icon and label.
        static let spacing: CGFloat = 2
        /// Icon size.
        static let iconSize: CGFloat = 22
        /// Diameter of the attention mark, ring included.
        static let attentionSize: CGFloat = 8
        /// The ring keeps the mark apart from a red or dark theme color.
        static let attentionRingWidth: CGFloat = 1
    }

    private static var localizedAttention: String {
        NSLocalizedString(
            "sidebar.chatButton.newActivity",
            value: "New activity",
            comment: "Sidebar bottom chat button - Accessibility value read while a conversation has unread results or a request waiting for an answer"
        )
    }

    private static var localizedTitle: String {
        NSLocalizedString(
            "sidebar.chatButton.title",
            value: "Chat",
            comment: "Sidebar bottom chat button title"
        )
    }
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: Constants.spacing) {
                if showsIcon {
                    Image(.sidebarChat)
                        .resizable()
                        .renderingMode(.template)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: Constants.iconSize, height: Constants.iconSize)
                        .foregroundColor(.white)
                }
                
                Text(Self.localizedTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.leading, showsIcon ? 0 : Constants.trailingPadding)
            .padding(.trailing, Constants.trailingPadding)
            .padding(.vertical, Constants.verticalPadding)
            .frame(
                minWidth: contentWidth,
                minHeight: contentHeight ?? Constants.iconSize,
                maxHeight: contentHeight
            )
            .themedBackground(isHovering ? Constants.hoveredBackgroundColor : Constants.backgroundColor)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Constants.borderColor, lineWidth: Constants.borderWidth)
                    .opacity(appearance.isDark ? 1 : 0)
            )
            // Inside the button's own frame, so the mark never moves a
            // neighbor and no hosting view clips it.
            .overlay(alignment: .topTrailing) {
                if attention.count > 0 {
                    Circle()
                        // Red, not the blue of the conversation list's unread dots:
                        // blue was tried on 2026-12-23 and was hard to tell from a
                        // blue theme color under it.
                        .fill(Color(nsColor: .systemRed))
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: Constants.attentionRingWidth))
                        .frame(width: Constants.attentionSize, height: Constants.attentionSize)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isHovering)
            .animation(.easeInOut(duration: 0.15), value: attention.count > 0)
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help(Self.localizedTitle)
        .accessibilityLabel(Self.localizedTitle)
        .accessibilityValue(attention.count > 0 ? Self.localizedAttention : "")
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

// MARK: - AppKit Wrapper

/// AppKit wrapper for `ChatButton`.
class ChatButtonNSView: NSView {
    private var hostingView: ThemedHostingView?
    private let action: () -> Void
    
    init(action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        setupHostingView(action: action)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func setupHostingView(action: @escaping () -> Void) {
        let hosting = ThemedHostingView(rootView: ChatButton(action: action))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        
        hosting.setContentHuggingPriority(.required, for: .horizontal)
        hosting.setContentHuggingPriority(.required, for: .vertical)
        hosting.setContentCompressionResistancePriority(.required, for: .horizontal)
        hosting.setContentCompressionResistancePriority(.required, for: .vertical)
        
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        
        self.hostingView = hosting
    }
}

// MARK: - Preview

#Preview("ChatButton") {
    ChatButton {
        print("Chat button clicked")
    }
    .frame(width: 61, height: 24)
}
