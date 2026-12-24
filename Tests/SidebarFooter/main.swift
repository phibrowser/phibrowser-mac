// Copyright 2026 Phinomenon Inc.
import AppKit
import SwiftUI

@main
struct FooterTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let state = SidebarBottomBarState()
        let visibleBounds = CGRect(x: 0, y: 0, width: 193, height: 24)
        let spacer = CGRect(x: 0, y: 0, width: 153, height: 24)
        let button = CGRect(x: 160, y: 0, width: 24, height: 24)
        state.itemFrames = [.spacer: spacer]
        precondition(state.arrangeTipAnchor(in: visibleBounds) == nil, "The empty slot is not a tip anchor")
        state.itemFrames[.downloads] = button
        precondition(state.arrangeTipAnchor(in: visibleBounds) == button, "Anchor to the actual visible button")
        state.draggedItem = .downloads
        precondition(state.arrangeTipAnchor(in: visibleBounds) == nil, "An empty drag slot is not an anchor")
        state.draggedItem = nil
        state.itemFrames[.profile] = CGRect(x: -30, y: 0, width: 24, height: 24)
        precondition(state.arrangeTipAnchor(in: visibleBounds) == button, "Ignore offscreen controls")
        state.itemFrames[.downloads] = CGRect(x: 8, y: 0, width: 24, height: 24)
        precondition(state.arrangeTipAnchor(in: visibleBounds)?.minX == 8, "Use the mirrored or updated frame")
        state.itemFrames = [:]
        precondition(state.arrangeTipAnchor(in: visibleBounds) == nil, "A removed anchor is no longer valid")
        let cards = NotificationCardManager()
        let suite = "SidebarFooterTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let libraryKey = PhiPreferences.GeneralSettings.sidebarBottomBarShowsLibrary.rawValue
        let root = SidebarBottomBarSwiftUI(state: state, downloadViewModel: DownloadButtonViewModel(),
            cardManager: cards, onFeedbackTap: {}, onBookmarkTap: {},
            onChatTap: {}, onCardEntryTap: {}, onMemoryTap: {}, onDownloadTap: {}, onLibraryTap: { _ in }, onArchiveTap: {})
            .defaultAppStorage(defaults)
        let oldOrder = "memory,downloads,profile,cardEntry,spacer,feedback,chat"
        precondition(SidebarBottomBarItem.order(from: oldOrder) ==
            [.memory, .downloads, .profile, .library, .archive, .cardEntry, .spacer, .feedback, .chat])
        precondition(SidebarBottomBarItem.library.visibilitySetting?.rawValue == libraryKey)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 193, height: 24),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Phi Sidebar Footer Fixture"
        var cases = 0
        let threshold = ChatButton.preferredContentWidth + 7 * 24 + 8 * 4 + 16
        let chatIconThreshold = ChatButton.preferredContentWidth + 6 * 24 + 16
        for width: CGFloat in [193, 217, 218, 260, 500, threshold - 1, threshold, threshold + 1,
                               chatIconThreshold - 1, chatIconThreshold] {
            for mask in 0..<64 {
                state.isMemoryHidden = mask & 1 != 0
                state.isFeedbackHidden = mask & 2 != 0
                state.isChatHidden = mask & 4 != 0
                cards.latestCard = mask & 8 != 0 ? nil : 1
                let showsLibrary = mask & 16 == 0
                state.isArchiveHidden = mask & 32 != 0
                if showsLibrary { defaults.removeObject(forKey: libraryKey) }
                else { defaults.set(false, forKey: libraryKey) }
                Probe.frames = [:]
                let host = NSHostingView(rootView: root)
                host.sizingOptions = []
                window.contentView = host
                window.setContentSize(NSSize(width: width, height: 24))
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
                let frames = Probe.frames
                var iconCount = 2 + (showsLibrary ? 1 : 0) + (state.isMemoryHidden ? 0 : 1)
                    + (cards.latestCard == nil ? 0 : 1) + (state.isArchiveHidden ? 0 : 1)
                let chatWidth = state.isChatHidden ? 0 : ChatButton.preferredContentWidth
                let allWidth = CGFloat(iconCount + 1) * 24 + chatWidth + 16
                    + CGFloat(iconCount + 1 + (state.isChatHidden ? 0 : 1)) * 4
                let feedbackVisible = !state.isFeedbackHidden && width >= allWidth
                precondition((frames["feedback"] != nil) == feedbackVisible, "Feedback must hide only when the full row does not fit: width \(width), mask \(mask), threshold \(allWidth)")
                let minimumChatWidth = state.isChatHidden ? 0 : ChatButton.titleOnlyContentWidth
                let archiveVisible = !state.isArchiveHidden
                    && CGFloat(iconCount + (feedbackVisible ? 1 : 0)) * 24 + minimumChatWidth + 16 <= width
                precondition((frames["archive"] != nil) == archiveVisible, "Archive must hide only when zero gaps do not fit: width \(width), mask \(mask)")
                if !state.isArchiveHidden && !archiveVisible { iconCount -= 1 }
                let expectedCount = iconCount + (feedbackVisible ? 1 : 0) + (state.isChatHidden ? 0 : 1)
                precondition(frames.count == expectedCount, "Missing controls: \(frames)")
                precondition((frames["library"] != nil) == showsLibrary)
                if let library = frames["library"] {
                    precondition(library.minX >= frames["profile"]!.maxX && library.maxX <= frames["download"]!.minX)
                }
                if let archive = frames["archive"] {
                    precondition(archive.minX >= (frames["library"] ?? frames["profile"]!).maxX
                                 && archive.maxX <= frames["download"]!.minX)
                }
                for (name, frame) in frames {
                    if name == "chat" {
                        let fitsIcon = CGFloat(iconCount) * 24 + chatWidth + 16 <= width
                        let expectedWidth = fitsIcon ? chatWidth : ChatButton.titleOnlyContentWidth
                        precondition(abs(frame.width - expectedWidth) <= 1 && frame.height == 22, "Chat title must remain complete")
                    } else {
                        precondition(abs(frame.width - 24) < 0.01 && abs(frame.height - 24) < 0.01,
                                     "\(name) must stay 24 points at \(width), mask \(mask): \(frame)")
                    }
                    precondition(frame.minX >= 8 - 0.01 && frame.maxX <= width - 8 + 0.01,
                                 "\(name) overflows at \(width), mask \(mask): \(frame)")
                    for (otherName, other) in frames where name != otherName {
                        precondition(!frame.intersects(other), "\(name) overlaps \(otherName)")
                    }
                }
                if mask == 0, width == 193 {
                    print("193pt all controls: \(frames)")
                }
                if mask == 0, width >= 260 {
                    precondition(frames["chat"]!.width > 24, "Wide footer must retain the localized Chat title")
                }
                cases += 1
            }
        }
        defaults.removeObject(forKey: libraryKey)
        state.isMemoryHidden = false
        state.isFeedbackHidden = false
        state.isChatHidden = false
        state.isArchiveHidden = false
        cards.latestCard = 1
        let liveHost = NSHostingView(rootView: root)
        liveHost.sizingOptions = []
        window.contentView = liveHost
        for width: CGFloat in [193, chatIconThreshold, 260, threshold - 1, threshold, threshold + 1, 193] {
            window.setContentSize(NSSize(width: width, height: 24))
            liveHost.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            for frame in Probe.frames.values {
                precondition(frame.minX >= 7.99 && frame.maxX <= width - 7.99, "Live resize must retain margins")
            }
            let expectedWidth = width >= chatIconThreshold ? ChatButton.preferredContentWidth : ChatButton.titleOnlyContentWidth
            precondition(abs(Probe.frames["chat"]!.width - expectedWidth) <= 1,
                         "Chat title must survive live resizing")
            precondition((Probe.frames["feedback"] != nil) == (width >= threshold), "Feedback must adapt during live resizing")
        }
        let withoutCardWidth = threshold - 24 - 4
        window.setContentSize(NSSize(width: withoutCardWidth, height: 24))
        for hasCard in [false, true, false] {
            cards.latestCard = hasCard ? 1 : nil
            liveHost.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            precondition(Probe.frames["chat"]!.width > 24, "Chat title must survive notification changes")
            precondition((Probe.frames["feedback"] != nil) == !hasCard, "Feedback must adapt to notification entry changes")
        }
        state.isMirrored = true
        liveHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(Probe.frames["library"]!.maxX <= Probe.frames["profile"]!.minX)
        precondition(Probe.frames["library"]!.minX >= Probe.frames["download"]!.maxX)
        state.isMirrored = false
        // The attention mark is drawn inside the Chat button's own frame. The
        // baseline is taken after the layout has left the mirrored order.
        liveHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let unmarked = Probe.frames
        ChatAttentionStore.shared.update(count: 2)
        liveHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(Probe.frames == unmarked, "The attention mark must not move a footer entry")
        if !CommandLine.arguments.contains("--marked") { ChatAttentionStore.shared.clear() }
        print("PASS: \(cases) rendered layouts plus live resize/card updates; title \(NSLocalizedString("sidebar.chatButton.title", comment: "")); language \(Locale.preferredLanguages.first ?? "unknown")")
        if CommandLine.arguments.contains("--preview") {
            state.isMemoryHidden = false
            state.isFeedbackHidden = false
            state.isChatHidden = false
            cards.latestCard = 1
            window.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 20) {
                Text("Sidebar footer · all eight entries").font(.headline)
                Text("193 pt · Feedback and Archive hidden")
                root.frame(width: 193, height: 24).border(Color.gray.opacity(0.4))
                Text("260 pt · full Chat title")
                root.frame(width: 260, height: 24).border(Color.gray.opacity(0.4))
                Text("Local fixture · actions disabled").font(.caption).foregroundStyle(.secondary)
            }.padding(24))
            window.setContentSize(NSSize(width: 340, height: 280))
            window.center()
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            app.run()
        }
    }
}
