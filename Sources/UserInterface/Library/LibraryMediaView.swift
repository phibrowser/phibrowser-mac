// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// Screenshots kept in Media, newest first. Clicking one previews it; Edit resumes its annotations.
struct LibraryMediaView: View {
    let store: ScreenshotMediaStore
    @Binding var query: String
    let isPreviewing: Bool
    let open: (UUID) -> Void
    let openPage: (String) -> Void
    let preview: (UUID) -> Void

    @State private var pendingDeletion: UUID?

    var body: some View {
        Group {
            if store.items.isEmpty {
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
                VStack(spacing: 0) {
                    DownloadsSearchField(text: $query, placeholder: NSLocalizedString("library.media.search", value: "Search Screenshots", comment: "Library Media - Placeholder for searching screenshots by page title or URL"))
                        .frame(maxWidth: 480)
                        .frame(height: 32)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                        // Find must not focus the field under the preview.
                        .disabled(isPreviewing)
                    grid(store.items(matching: query))
                }
            }
        }
        .onAppear { store.loadIfNeeded() }
        // Media's buttons and menus stay system-styled, not in the Library's theme tint.
        .tint(nil)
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
    private func grid(_ items: [ScreenshotMediaStore.Item]) -> some View {
        if items.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 36))
                Text(NSLocalizedString("library.media.noSearchResults", value: "No Matching Screenshots", comment: "Library Media - Shown when no screenshot's page title or URL matches the search"))
            }
            .themedForeground(.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 12)], spacing: 12) {
                    ForEach(items) { item in
                        LibraryMediaCard(item: item, previewURL: store.previewURL(for: item.id))
                            .onTapGesture { preview(item.id) }
                            .draggable(LibraryMediaFile(document: item.document, store: store))
                            .contextMenu { menu(for: item) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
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
            Self.copyImage(item.id, store: store)
        }
        LibraryMediaShareLink(item: item, store: store)
        #if DEBUG || NIGHTLY_BUILD
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([store.originalURL(for: item.id)])
        } label: {
            Text(verbatim: "[Debug] Show in Finder")
        }
        #endif
        Divider()
        Button(NSLocalizedString("library.media.delete", value: "Delete", comment: "Library Media - Deletes a saved screenshot and its annotations"), role: .destructive) {
            pendingDeletion = item.id
        }
    }

    /// The clipboard is claimed at once, so nothing copied earlier, such as the unredacted
    /// capture, can be pasted while the flattened image is still being rendered.
    static func copyImage(_ id: UUID, store: ScreenshotMediaStore) {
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

/// The flattened screenshot as a PNG file named after its page, written only when
/// a drop target or share service asks for it.
struct LibraryMediaFile: Transferable {
    let document: ScreenshotMediaDocument
    let store: ScreenshotMediaStore

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .png) { file in
            SentTransferredFile(try await file.write())
        }
    }

    /// The share sheet asks for the file several times, blocking the main thread for up to
    /// two seconds each, so this stays off the main actor and writes each edit once.
    private func write() async throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaExport", isDirectory: true)
            .appendingPathComponent(document.id.uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(PageScreenshotPresenter.suggestedFileName(title: document.title))
        if ScreenshotMediaStore.isFile(url, currentFor: document) { return url }
        guard let data = await store.flattenedPNG(of: document) else {
            AppLogWarn("[ScreenshotMedia] Export failed for \(document.id)")
            throw CocoaError(.fileReadUnknown)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: document.modifiedAt], ofItemAtPath: url.path)
        return url
    }
}

private struct LibraryMediaShareLink: View {
    let item: ScreenshotMediaStore.Item
    let store: ScreenshotMediaStore

    var body: some View {
        ShareLink(item: LibraryMediaFile(document: item.document, store: store),
                  preview: SharePreview(LibraryMediaCard.title(of: item))) {
            Label(NSLocalizedString("library.media.share", value: "Share", comment: "Library Media - Shares a saved screenshot with its annotations through the system share menu"),
                  systemImage: "square.and.arrow.up")
        }
    }
}

/// A screenshot raised above the whole Library; the scrim or Escape returns to Media.
struct LibraryMediaPreview: View {
    let store: ScreenshotMediaStore
    /// What previous and next move through: the grid as currently searched.
    let items: [ScreenshotMediaStore.Item]
    let id: UUID
    let topInset: CGFloat
    let close: () -> Void
    let step: (Int) -> Void
    let edit: (UUID) -> Void
    let openPage: (String) -> Void

    private struct Loaded {
        let id: UUID
        let image: NSImage
        let pixelSize: CGSize
    }

    private struct LoadKey: Hashable {
        let id: UUID
        let revision: Int?
    }

    struct Layout: Equatable {
        var imageSize: CGSize
        var scrolls: Bool
    }

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: Loaded?
    @State private var failedID: UUID?

    private static let stageInset = CGSize(width: 40, height: 24)
    /// Narrower than this, a fitted long page is unreadable, so it scrolls instead.
    static let minimumFitWidth: CGFloat = 320
    static let scrollingWidth: CGFloat = 900
    /// The editor takes the panel's place, so it shares the panel's geometry.
    static let panelInset: CGFloat = 16
    static let cornerRadius: CGFloat = 14

    private func color(_ value: ThemedColor) -> Color {
        value.swiftUIColor(theme: theme, appearance: appearance)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(appearance.isDark ? 0.4 : 0.22)
                .contentShape(.rect)
                .onTapGesture(perform: close)
            if let item = store.item(for: id) {
                panel(item)
                    .padding(.top, topInset)
                    .padding(Self.panelInset)
            }
        }
        // The preview revision moves with every saved edit, so the preview follows the editor.
        .task(id: LoadKey(id: id, revision: store.item(for: id)?.previewRevision)) {
            let id = id
            guard store.item(for: id) != nil else { return }
            guard let png = await store.flattenedPNG(id: id), let image = NSImage(data: png) else {
                if loaded?.id != id { failedID = id }
                return
            }
            let rep = image.representations.first
            let pixelSize = rep.map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
            loaded = Loaded(id: id, image: image, pixelSize: pixelSize)
        }
        .tint(nil)
    }

    private func panel(_ item: ScreenshotMediaStore.Item) -> some View {
        VStack(spacing: 0) {
            if #available(macOS 26.0, *) {
                // Long pages scroll under the glass.
                stage(item)
                    .safeAreaBar(edge: .top, spacing: 0) { glassToolbar(item) }
            } else {
                toolbar(item)
                stage(item)
            }
            if let url = item.document.sourceURL, !url.isEmpty {
                LibraryMediaSourceLink(url: url) { openPage(url) }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
            }
        }
        .background {
            ZStack {
                Rectangle().fill(.thickMaterial)
                color(.windowBackground).opacity(0.6)
            }
        }
        .clipShape(.rect(cornerRadius: Self.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .strokeBorder(color(.border), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.25), radius: 30, x: 0, y: 12)
    }

    private func toolbar(_ item: ScreenshotMediaStore.Item) -> some View {
        HStack(spacing: 2) {
            closeButton
            stepButtons(item)
            heading(item)
                .padding(.leading, 8)
            Spacer(minLength: 16)
            exportButtons(item)
            editButton(item)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .padding(.leading, 6)
        }
        .buttonStyle(.accessoryBar)
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 12)
        .frame(height: 52)
    }

    @available(macOS 26.0, *)
    private func glassToolbar(_ item: ScreenshotMediaStore.Item) -> some View {
        HStack(spacing: 8) {
            glassGroup { closeButton }
            glassGroup { stepButtons(item) }
            heading(item)
                .padding(.leading, 4)
            Spacer(minLength: 16)
            glassGroup { exportButtons(item) }
            glassGroup {
                editButton(item)
                    .buttonStyle(LibraryMediaGlassButtonStyle(horizontalPadding: 10))
            }
        }
        .buttonStyle(LibraryMediaGlassButtonStyle())
        .font(.system(size: 14, weight: .medium))
        .padding(.horizontal, 12)
        .frame(height: 60)
    }

    @available(macOS 26.0, *)
    private func glassGroup(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 2, content: content)
            .padding(3)
            .glassEffect(.regular, in: .capsule)
            // Glass has no option to drop its shadow, so clip it. A GlassEffectContainer
            // would draw the shadow outside this clip.
            .clipShape(.capsule)
    }

    private var closeButton: some View {
        toolbarButton(NSLocalizedString("library.media.closePreview", value: "Close", comment: "Library Media - Closes the screenshot preview and returns to the Media grid"),
                      symbol: "xmark", action: close)
    }

    @ViewBuilder
    private func stepButtons(_ item: ScreenshotMediaStore.Item) -> some View {
        let index = items.firstIndex { $0.id == item.id }
        toolbarButton(NSLocalizedString("library.media.previous", value: "Previous Screenshot", comment: "Library Media - Shows the newer screenshot in the preview"),
                      symbol: "chevron.left") { step(-1) }
            .disabled(index.map { $0 == 0 } ?? true)
        toolbarButton(NSLocalizedString("library.media.next", value: "Next Screenshot", comment: "Library Media - Shows the older screenshot in the preview"),
                      symbol: "chevron.right") { step(1) }
            .disabled(index.map { $0 == items.count - 1 } ?? true)
    }

    @ViewBuilder
    private func exportButtons(_ item: ScreenshotMediaStore.Item) -> some View {
        LibraryMediaShareLink(item: item, store: store)
            .labelStyle(.iconOnly)
            .help(NSLocalizedString("library.media.share", value: "Share", comment: "Library Media - Shares a saved screenshot with its annotations through the system share menu"))
        toolbarButton(NSLocalizedString("library.media.copyImage", value: "Copy Image", comment: "Library Media - Context menu item to copy a screenshot with its annotations"),
                      symbol: "doc.on.doc") {
            LibraryMediaView.copyImage(item.id, store: store)
        }
    }

    private func editButton(_ item: ScreenshotMediaStore.Item) -> some View {
        Button {
            edit(item.id)
        } label: {
            Label(NSLocalizedString("library.media.edit", value: "Edit", comment: "Library Media - Context menu item to reopen a screenshot in the editor"),
                  systemImage: "pencil")
        }
    }

    /// Area captures are named by their time alone; their page title rarely describes them.
    private func heading(_ item: ScreenshotMediaStore.Item) -> some View {
        let showsTitle = item.document.captureKind == .fullPage && !item.document.title.isEmpty
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if showsTitle {
                Text(verbatim: item.document.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
            }
            Text(item.document.createdAt, format: .relative(presentation: .named))
                .font(.system(size: showsTitle ? 13 : 14, weight: showsTitle ? .regular : .semibold))
                .themedForeground(showsTitle ? .textSecondary : .textPrimary)
                .lineLimit(1)
                .fixedSize()
                .help(item.document.createdAt.formatted(date: .abbreviated, time: .shortened))
        }
    }

    private func toolbarButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
        }
        .help(title)
    }

    private func stage(_ item: ScreenshotMediaStore.Item) -> some View {
        GeometryReader { proxy in
            stage(item, in: proxy.size)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    @ViewBuilder
    private func stage(_ item: ScreenshotMediaStore.Item, in size: CGSize) -> some View {
        let well = CGSize(width: max(1, size.width - Self.stageInset.width * 2),
                          height: max(1, size.height - Self.stageInset.height * 2))
        if let loaded, loaded.id == item.id {
            let layout = Self.layout(natural: CGSize(width: loaded.pixelSize.width / displayScale,
                                                     height: loaded.pixelSize.height / displayScale),
                                     in: well)
            let image = Image(nsImage: loaded.image)
                .resizable()
                .interpolation(.high)
                .frame(width: layout.imageSize.width, height: layout.imageSize.height)
                // Area captures carry their own rounded corners.
                .clipShape(.rect(cornerRadius: item.document.captureKind == .fullPage ? 8 : 0))
                .shadow(color: .black.opacity(0.18), radius: 14, x: 0, y: 6)
                .draggable(LibraryMediaFile(document: item.document, store: store))
            if layout.scrolls {
                ScrollView(.vertical) {
                    image
                        .padding(.vertical, Self.stageInset.height)
                        .frame(maxWidth: .infinity)
                }
            } else {
                image
            }
        } else if failedID == item.id {
            Text(NSLocalizedString("library.media.openFailed", value: "This screenshot could not be opened.", comment: "Library Media - Toast when a saved screenshot's image cannot be read"))
                .themedForeground(.textSecondary)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    /// Fits the whole image unless that leaves a long page too narrow to read; then it scrolls.
    static func layout(natural: CGSize, in well: CGSize) -> Layout {
        guard natural.width > 0, natural.height > 0 else { return Layout(imageSize: .zero, scrolls: false) }
        let scale = min(1, well.width / natural.width, well.height / natural.height)
        let fitted = CGSize(width: natural.width * scale, height: natural.height * scale)
        if fitted.width >= min(natural.width, minimumFitWidth) {
            return Layout(imageSize: fitted, scrolls: false)
        }
        let width = min(natural.width, well.width, scrollingWidth)
        return Layout(imageSize: CGSize(width: width, height: natural.height * width / natural.width), scrolls: true)
    }
}

/// A button inside a glass capsule, highlighted on hover like Safari's toolbar.
private struct LibraryMediaGlassButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        Highlight(configuration: configuration, horizontalPadding: horizontalPadding)
    }

    private struct Highlight: View {
        let configuration: Configuration
        let horizontalPadding: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, horizontalPadding)
                .frame(minWidth: 30)
                .frame(height: 30)
                .opacity(isEnabled ? 1 : 0.3)
                .background {
                    Capsule()
                        .fill(.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.14 : hovering ? 0.07 : 0))
                }
                .contentShape(.capsule)
                .onHover { hovering = $0 }
        }
    }
}

/// The page a screenshot came from; clicking opens it in a new tab.
private struct LibraryMediaSourceLink: View {
    let url: String
    let open: () -> Void

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                Text(verbatim: Self.display(url))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.system(size: 12))
            .themedForeground(hovering ? .textPrimary : .textSecondary)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background {
                Capsule()
                    .fill(ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance)
                        .opacity(hovering ? 0.1 : 0.06))
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 560)
        .onHover { hovering = $0 }
        .help(url)
    }

    static func display(_ url: String) -> String {
        guard let components = URLComponents(string: url), let host = components.host else { return url }
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = components.percentEncodedPath == "/" ? "" : components.percentEncodedPath
        let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return (bareHost + path + query).removingPercentEncoding ?? bareHost + path + query
    }
}

/// A Media tile: the screenshot alone; its page and time appear in the preview.
private struct LibraryMediaCard: View {
    let item: ScreenshotMediaStore.Item
    let previewURL: URL

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @State private var preview: NSImage?
    @State private var hovering = false

    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(ThemedColor.textPrimary.swiftUIColor(theme: theme, appearance: appearance)
                .opacity(hovering ? 0.09 : 0.045))
            .aspectRatio(5 / 4, contentMode: .fit)
            .overlay {
                if let preview {
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .clipShape(.rect(cornerRadius: item.document.captureKind == .fullPage ? 4 : 0))
                        .shadow(color: .black.opacity(0.14), radius: 5, x: 0, y: 2)
                        .padding(18)
                }
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .accessibilityElement()
            .accessibilityLabel(Self.title(of: item))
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
}
