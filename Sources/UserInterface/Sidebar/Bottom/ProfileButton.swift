// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI

/// Shared avatar control for the sidebar and horizontal tab strip.
struct ProfileButton: NSViewRepresentable {
    enum Surface {
        case sidebar
        case tabStrip
    }

    let surface: Surface

    func makeNSView(context: Context) -> AvatarButton {
        let button = AvatarButton(frame: .zero)
        button.surface = surface
        return button
    }

    func updateNSView(_ nsView: AvatarButton, context: Context) {
        nsView.surface = surface
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AvatarButton, context: Context) -> CGSize? {
        CGSize(width: 24, height: 24)
    }

    final class AvatarButton: NSButton {
        var surface: Surface = .sidebar

        // NSButton otherwise derives its minimum size from the full-resolution
        // avatar, which can overflow a fixed SwiftUI frame.
        override var intrinsicContentSize: NSSize {
            NSSize(width: 24, height: 24)
        }

        private var cancellables = Set<AnyCancellable>()
        private var requestedDownloads = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            title = ""
            isBordered = false
            imagePosition = .imageOnly
            imageScaling = .scaleProportionallyUpOrDown
            wantsLayer = true
            layer?.cornerRadius = 12
            layer?.masksToBounds = true
            layer?.borderWidth = 1
            layer?.borderColor = NSColor(resource: .commonBorder).cgColor
            toolTip = NSLocalizedString("profile.button.accessibilityLabel", value: "Profile menu", comment: "Profile button - Opens the account and browser actions menu")
            setAccessibilityLabel(toolTip)
            setAccessibilityIdentifier("profile.menuButton")
            target = self
            action = #selector(showProfileMenu)
            for name in [AccountController.avatarDidChange, .mainAccountChanged, .browserAccessStateDidChange] {
                NotificationCenter.default.publisher(for: name)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.updateAvatar() }
                    .store(in: &cancellables)
            }
            SpaceManager.shared.$spaces
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateAvatar() }
                .store(in: &cancellables)
            updateAvatar()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func updateAvatar() {
            // AccountController warms this owner-checked cache from disk before
            // refreshing remotely, and publishes editor saves through the same path.
            let controller = AccountController.shared
            if !ApplicationState.shared.isGuest,
               let account = controller.account,
               let data = controller.avatarPNG(for: account),
               let avatar = NSImage(data: data) {
                image = avatar
                layer?.borderWidth = 1
            } else if let initialImage = Self.spaceInitialImage() {
                // Signed out: the person silhouette says nothing about which
                // Profile this window is in, so show the active Space's
                // initial in its color.
                image = initialImage
                layer?.borderWidth = 0
            } else {
                image = NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)
                layer?.borderWidth = 0
            }
        }

        /// A filled circle with the active Space's first letter, or nil when
        /// no Space is active yet.
        private static func spaceInitialImage() -> NSImage? {
            let manager = SpaceManager.shared
            guard let space = manager.spaces.first(where: { $0.spaceId == manager.activeSpaceId }),
                  let letter = space.name.trimmingCharacters(in: .whitespaces).first else { return nil }
            let hex = space.colorHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            let fill = UInt32(hex, radix: 16).map { NSColor(hex: Int($0)) } ?? NSColor.systemGray
            let size = NSSize(width: 48, height: 48)
            return NSImage(size: size, flipped: false) { rect in
                fill.setFill()
                NSBezierPath(ovalIn: rect).fill()
                let text = String(letter).uppercased() as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 24, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
                let textSize = text.size(withAttributes: attributes)
                text.draw(at: NSPoint(x: (rect.width - textSize.width) / 2,
                                      y: (rect.height - textSize.height) / 2),
                          withAttributes: attributes)
                return true
            }
        }

        @objc private func selectDownloads() {
            requestedDownloads = true
        }

        @objc private func showProfileMenu() {
            // Existing menu actions resolve the active browser window. Activate
            // the clicked surface first, including when it was a background window.
            window?.makeKeyAndOrderFront(nil)
            let menu = NSMenu()
            AppController.shared.populateProfileMenu(menu)
            if let downloads = menu.item(withTag: CommandWrapper.IDC_SHOW_DOWNLOADS.rawValue) {
                downloads.target = self
                downloads.action = #selector(selectDownloads)
            }
            requestedDownloads = false
            // NSButton uses flipped coordinates, and NSMenu anchors its top edge.
            let y = surface == .sidebar ? bounds.minY - menu.size.height - 5 : bounds.maxY + 5
            menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: y), in: self)
            // Start after native menu tracking ends, so it cannot cover the flight.
            if requestedDownloads {
                requestedDownloads = false
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window = self.window,
                          let owner = BrowserWindowControllersManager.shared.findControllerWith(window: window)
                              as? SpaceSessionWindowController else { return }
                    owner.showLibrary(from: self, section: .downloads)
                }
            }
        }
    }
}
