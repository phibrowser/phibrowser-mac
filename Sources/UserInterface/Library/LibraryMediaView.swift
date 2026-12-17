// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// Screenshots kept in Media, newest first. Clicking one previews it; Edit resumes its annotations.
struct LibraryMediaView: View {
    let store: ScreenshotMediaStore
    let open: (UUID) -> Void
    let openPage: (String) -> Void

    @State private var pendingDeletion: UUID?
    @State private var previewing: UUID?

    var body: some View {
        Group {
            if let item = previewing.flatMap(store.item(for:)) {
                LibraryMediaPreview(item: item, store: store,
                                    close: { previewing = nil },
                                    edit: { open(item.id) },
                                    copy: { copyImage(item.id) })
            } else if store.items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 36))
                    Text(store.isLoaded
                         ? NSLocalizedString("library.media.empty", value: "No Screenshots", comment: "Library Media - Empty state title when no screenshots are kept")
                         : NSLocalizedString("library.media.loading", value: "Loading Screenshots…", comment: "Library Media - Shown while saved screenshots are read from disk"))
                    if store.isLoaded {
                        Text(NSLocalizedString("library.media.emptyDetail", value: "Screenshots you take of a page are kept here, ready to edit again.", comment: "Library Media - Empty state explanation of where screenshots come from"))
                            .font(.callout)
                            .multilineTextAlignment(.center)
                    }
                }
                .themedForeground(.textSecondary)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 16)], spacing: 20) {
                        ForEach(store.items) { item in
                            LibraryMediaCard(item: item, previewURL: store.previewURL(for: item.id))
                                .onTapGesture { previewing = item.id }
                                .draggable(LibraryMediaFile(item: item, store: store))
                                .contextMenu { menu(for: item) }
                        }
                    }
                    .padding(24)
                }
            }
        }
        .onAppear { store.loadIfNeeded() }
        .confirmationDialog(
            NSLocalizedString("library.media.deleteTitle", value: "Delete this screenshot?", comment: "Library Media - Confirmation title before deleting a saved screenshot"),
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
        ) {
            Button(NSLocalizedString("library.media.delete", value: "Delete", comment: "Library Media - Deletes a saved screenshot and its annotations"), role: .destructive) {
                if let pendingDeletion { store.delete(id: pendingDeletion) }
                pendingDeletion = nil
            }
        } message: {
            Text(NSLocalizedString("library.media.deleteMessage", value: "The screenshot and its annotations will be removed from Media.", comment: "Library Media - Explanation in the delete confirmation"))
        }
    }

    @ViewBuilder
    private func menu(for item: ScreenshotMediaStore.Item) -> some View {
        Button(NSLocalizedString("library.media.edit", value: "Edit", comment: "Library Media - Context menu item to reopen a screenshot in the editor")) {
            open(item.id)
        }
        if let url = item.document.sourceURL, !url.isEmpty {
            Button(NSLocalizedString("library.media.openPage", value: "Open Page", comment: "Library Media - Context menu item to open the page a screenshot was taken from")) {
                openPage(url)
            }
        }
        Button(NSLocalizedString("library.media.copyImage", value: "Copy Image", comment: "Library Media - Context menu item to copy a screenshot with its annotations")) {
            copyImage(item.id)
        }
        LibraryMediaShareLink(item: item, store: store)
        Divider()
        Button(NSLocalizedString("library.media.delete", value: "Delete", comment: "Library Media - Deletes a saved screenshot and its annotations"), role: .destructive) {
            pendingDeletion = item.id
        }
    }

    /// The clipboard is claimed at once, so nothing copied earlier, such as the unredacted
    /// capture, can be pasted while the flattened image is still being rendered.
    private func copyImage(_ id: UUID) {
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.clearContents()
        Task {
            let png = await store.flattenedPNG(id: id)
            guard pasteboard.changeCount == changeCount else { return }
            guard let png else {
                AppLogWarn("[ScreenshotMedia] Copy failed for \(id)")
                OverlayToastCenter.shared.show(
                    title: NSLocalizedString("library.media.copyFailed", value: "Could not copy the screenshot", comment: "Library Media - Toast when a saved screenshot could not be copied to the clipboard"),
                    in: .activeWindow)
                return
            }
            pasteboard.setData(png, forType: .png)
            OverlayToastCenter.shared.show(
                title: NSLocalizedString("library.media.copied", value: "Screenshot copied", comment: "Library Media - Toast after copying a saved screenshot to the clipboard"),
                in: .activeWindow)
        }
    }
}

/// The flattened screenshot as a PNG file named after its page, rendered only when
/// a drop target or share service asks for it. The original never leaves Phi.
private struct LibraryMediaFile: Transferable {
    let id: UUID
    let title: String
    let store: ScreenshotMediaStore

    init(item: ScreenshotMediaStore.Item, store: ScreenshotMediaStore) {
        id = item.id
        title = item.document.title
        self.store = store
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .png) { file in
            SentTransferredFile(try await file.write())
        }
    }

    @MainActor
    private func write() async throws -> URL {
        guard let png = await store.flattenedPNG(id: id) else {
            AppLogWarn("[ScreenshotMedia] Export failed for \(id)")
            throw CocoaError(.fileReadUnknown)
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaExport", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(PageScreenshotPresenter.suggestedFileName(title: title))
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: url, options: .atomic)
        }.value
        return url
    }
}

private struct LibraryMediaShareLink: View {
    let item: ScreenshotMediaStore.Item
    let store: ScreenshotMediaStore

    var body: some View {
        ShareLink(item: LibraryMediaFile(item: item, store: store),
                  preview: SharePreview(LibraryMediaCard.title(of: item))) {
            Label(NSLocalizedString("library.media.share", value: "Share", comment: "Library Media - Shares a saved screenshot with its annotations through the system share menu"),
                  systemImage: "square.and.arrow.up")
        }
    }
}

/// The flattened screenshot inside the Library, so browsing Media keeps the Library open.
private struct LibraryMediaPreview: View {
    let item: ScreenshotMediaStore.Item
    let store: ScreenshotMediaStore
    let close: () -> Void
    let edit: () -> Void
    let copy: () -> Void

    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: close) {
                    Label(NSLocalizedString("library.media.back", value: "Back", comment: "Library Media - Returns from a screenshot preview to the Media grid"),
                          systemImage: "chevron.left")
                }
                Text(verbatim: LibraryMediaCard.title(of: item))
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button(NSLocalizedString("library.media.edit", value: "Edit", comment: "Library Media - Context menu item to reopen a screenshot in the editor"),
                       action: edit)
                LibraryMediaShareLink(item: item, store: store)
                Button(NSLocalizedString("library.media.copyImage", value: "Copy Image", comment: "Library Media - Context menu item to copy a screenshot with its annotations"),
                       action: copy)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            Divider()
            GeometryReader { proxy in
                if let image {
                    ScrollView(.vertical) {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: max(1, min(proxy.size.width - 48, image.size.width)))
                            .draggable(LibraryMediaFile(item: item, store: store))
                            .padding(24)
                            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    }
                } else {
                    Group {
                        if failed {
                            Text(NSLocalizedString("library.media.openFailed", value: "This screenshot could not be opened.", comment: "Library Media - Toast when a saved screenshot's image cannot be read"))
                                .themedForeground(.textSecondary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // The preview revision moves with every saved edit, so the preview follows the editor.
        .task(id: item.previewRevision) {
            guard let png = await store.flattenedPNG(id: item.id), let loaded = NSImage(data: png) else {
                failed = image == nil
                return
            }
            image = loaded
        }
    }
}

private struct LibraryMediaCard: View {
    let item: ScreenshotMediaStore.Item
    let previewURL: URL

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @State private var preview: NSImage?
    @State private var hovering = false

    private func color(_ value: ThemedColor) -> Color {
        value.swiftUIColor(theme: theme, appearance: appearance)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay(alignment: .top) {
                    if let preview {
                        Image(nsImage: preview)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
                .clipShape(.rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(color(.border), lineWidth: 1)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Self.title(of: item))
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.system(size: 11))
                    .themedForeground(.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
        .padding(8)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(color(.hover).opacity(hovering ? 1 : 0))
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .help(item.document.sourceURL ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .task(id: item.previewRevision) {
            let url = previewURL
            let data = await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
            if let data, let image = NSImage(data: data) { preview = image }
        }
    }

    static func title(of item: ScreenshotMediaStore.Item) -> String {
        item.document.title.isEmpty
            ? NSLocalizedString("library.media.untitled", value: "Untitled", comment: "Library Media - Title of a screenshot whose page had no title")
            : item.document.title
    }

    private var subtitle: String {
        let date = item.document.createdAt.formatted(date: .abbreviated, time: .shortened)
        guard let host = item.document.sourceURL.flatMap({ URL(string: $0)?.host() }) else { return date }
        return "\(host) · \(date)"
    }
}
