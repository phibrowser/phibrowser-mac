// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import AVKit
import CoreTransferable
import QuickLookThumbnailing
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

private extension LibraryMediaSource {
    var title: String {
        switch self {
        case .phiCaptures:
            NSLocalizedString("library.media.sources.phiCaptures", value: "Phi Captures", comment: "Library Media - Source for editable screenshots taken in Phi")
        case .screenshots:
            NSLocalizedString("library.media.sources.screenshots", value: "System Screenshots", comment: "Library Media - Source for macOS screenshots in all three folders")
        case .downloads:
            NSLocalizedString("library.media.sources.downloads", value: "Downloads", comment: "Library Media - Source for images and videos in the Downloads folder")
        case .desktop:
            NSLocalizedString("library.media.sources.desktop", value: "Desktop", comment: "Library Media - Source for images and videos on the Desktop")
        case .documents:
            NSLocalizedString("library.media.sources.documents", value: "Documents", comment: "Library Media - Source for images and videos in the Documents folder")
        }
    }
}

/// Phi captures and referenced local files share one searchable grid.
struct LibraryMediaView: View {
    let store: ScreenshotMediaStore
    @Binding var query: String
    let isPreviewing: Bool
    /// Beside the page in the Library sidebar: narrow margins and tiles.
    let compact: Bool
    let open: (UUID) -> Void
    let openPage: (String) -> Void
    let preview: (UUID) -> Void

    /// Finds the window showing this page, for the delete confirmation.
    @State private var windowAnchor: NSView?
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    private var sources: LibraryMediaSources { store.sources }
    private var margin: CGFloat { compact ? 10 : 20 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                DownloadsSearchField(text: $query, placeholder: NSLocalizedString("library.media.search", value: "Search Media", comment: "Library Media - Search by file name, page title or URL"),
                                     isSubtle: compact)
                    .frame(height: 32)
                sourceMenu
            }
            .frame(maxWidth: 600)
            .padding(.horizontal, margin)
            .padding(.vertical, compact ? 10 : 16)
            .disabled(isPreviewing)

            if sources.needsSetup {
                sourceSetup
                    .frame(maxWidth: 600)
                    .padding(.horizontal, margin)
                    .padding(.bottom, 16)
                    .disabled(isPreviewing)
            }
            if !sources.unavailable.isEmpty {
                let names = LibraryMediaSource.allCases.filter(sources.unavailable.contains).map(\.title)
                Text(String(format: NSLocalizedString("library.media.unavailable", value: "Couldn’t access %@. Check Files and Folders in System Settings.", comment: "Library Media - %@ lists inaccessible folders"), names.formatted()))
                    .font(.callout)
                    .themedForeground(.textSecondary)
                    .padding(.horizontal, margin)
                    .padding(.bottom, 12)
            }
            grid(store.libraryItems(matching: query))
        }
        .onAppear {
            if sources.enabled.contains(.phiCaptures) { store.loadIfNeeded() }
            sources.appear()
        }
        .onDisappear { sources.disappear() }
        // Media's buttons and menus stay system-styled, not in the Library's theme tint.
        .tint(nil)
        .background {
            HeaderControlAnchorView { view in
                if windowAnchor !== view { windowAnchor = view }
            }
        }
    }

    private func sourceToggle(_ source: LibraryMediaSource) -> some View {
        Toggle(source.title, isOn: Binding(
            get: { sources.enabled.contains(source) },
            set: { value in
                sources.setEnabled(value, for: source)
                if value && source == .phiCaptures { store.loadIfNeeded() }
            }
        ))
    }

    private var sourceSetup: some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 16))
        let toggles = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            VStack(alignment: .leading, spacing: 8) {
                Text(NSLocalizedString("library.media.sources.setupDescription", value: "Web page screenshots you take in Phi appear here.", comment: "Library Media - First line of the first-use prompt, above the choice of folders to show as well"))
                Text(NSLocalizedString("library.media.sources.setupTitle", value: "Also show images and videos from:", comment: "Library Media - First-use prompt above checkboxes for the Downloads, Desktop and Documents folders"))
                    .themedForeground(.textSecondary)
                toggles {
                    ForEach([LibraryMediaSource.downloads, .desktop, .documents], id: \.self) { source in
                        sourceToggle(source)
                            .accessibilityIdentifier("library.media.setup.\(source.rawValue)")
                    }
                }
                .toggleStyle(.checkbox)
            }
            if !compact { Spacer(minLength: 0) }
            Button(NSLocalizedString("library.media.sources.setupDone", value: "Done", comment: "Library Media - Closes the first-use prompt for choosing folders")) {
                sources.finishSetup()
            }
            .accessibilityIdentifier("library.media.setup.done")
        }
        .font(.system(size: 13))
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .themedFill(.textPrimary.withAlphaComponent(0.05))
        }
    }

    private var sourceMenu: some View {
        Menu {
            ForEach(LibraryMediaSource.allCases, id: \.self) { source in
                if source == .downloads { Divider() }
                sourceToggle(source)
            }
        } label: {
            let title = NSLocalizedString("library.media.sources.title", value: "Media Sources", comment: "Library Media - Menu for choosing which local media to show")
            if compact {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .accessibilityLabel(title)
            } else {
                Label(title, systemImage: "line.3.horizontal.decrease.circle")
            }
        }
        .fixedSize()
        .controlSize(compact ? .regular : .large)
        // Matches the profile filter in the Downloads section.
        .tint(compact ? ThemedColor.bookmarkFolderStroke.swiftUIColor(theme: theme, appearance: appearance) : nil)
        .accessibilityIdentifier("library.media.sources")
    }

    @ViewBuilder
    private func grid(_ items: [LibraryMediaItem]) -> some View {
        if items.isEmpty {
            let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(spacing: 12) {
                Image(systemName: searching ? "magnifyingglass" : "photo.on.rectangle")
                    .font(.system(size: 36))
                if sources.isLoading || (sources.enabled.contains(.phiCaptures) && !store.isLoaded) {
                    Text(NSLocalizedString("library.media.loading", value: "Loading Media…", comment: "Library Media - Shown while loading images and videos"))
                } else if searching {
                    Text(NSLocalizedString("library.media.noSearchResults", value: "No Matching Media", comment: "Library Media - No items match the search"))
                } else {
                    Text(NSLocalizedString("library.media.empty", value: "No Media", comment: "Library Media - Empty state title when no media is available"))
                    Text(NSLocalizedString("library.media.emptyDetail", value: "Choose Media Sources to show Phi captures, system screenshots, images and videos.", comment: "Library Media - Explains how to choose sources for an empty grid"))
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
            }
            .themedForeground(.textSecondary)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 110 : 180, maximum: 260), spacing: compact ? 8 : 12)],
                          spacing: compact ? 8 : 12) {
                    ForEach(items) { item in
                        Group {
                            switch item {
                            case .capture(let capture):
                                LibraryMediaCard(item: item, store: store)
                                    .draggable(LibraryMediaFile(document: capture.document, store: store))
                                    .contextMenu { menu(for: capture) }
                            case .file(let file):
                                LibraryMediaCard(item: item, store: store)
                                    .draggable(file.url)
                                    .contextMenu { fileMenu(file) }
                            }
                        }
                        .onTapGesture { preview(item.id) }
                    }
                }
                .padding(.horizontal, margin)
                .padding(.bottom, margin)
            }
        }
    }

    @ViewBuilder
    private func fileMenu(_ file: LocalMediaFile) -> some View {
        Button(NSLocalizedString("library.media.openFile", value: "Open", comment: "Library Media - Opens a local file in its default app")) {
            NSWorkspace.shared.open(file.url)
        }
        Button(NSLocalizedString("library.media.reveal", value: "Show in Finder", comment: "Library Media - Reveals a local file in Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([file.url])
        }
        Button(NSLocalizedString("library.media.copyFile", value: "Copy", comment: "Library Media - Copies a local file to the clipboard")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([file.url as NSURL])
        }
        ShareLink(item: file.url)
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
            confirmDeletion(of: item.id)
        }
    }

    private func confirmDeletion(of id: UUID) {
        let configuration = PhiAlertAppKitConfiguration(
            title: NSLocalizedString("library.media.deleteTitle", value: "Delete this screenshot?", comment: "Library Media - Confirmation title before deleting a saved screenshot"),
            message: NSLocalizedString("library.media.deleteMessage", value: "The screenshot and its annotations will be removed from Media.", comment: "Library Media - Explanation in the delete confirmation"),
            style: .critical,
            defaultButton: .noButton,
            secondaryAction: PhiAlertAppKitAction(NSLocalizedString("history.delete.cancelButton", value: "Cancel", comment: "History - Cancel deletion"),
                                                  response: .alertSecondButtonReturn),
            primaryAction: PhiAlertAppKitAction(NSLocalizedString("library.media.delete", value: "Delete", comment: "Library Media - Deletes a saved screenshot and its annotations"),
                                                response: .alertFirstButtonReturn))
        windowAnchor?.window?.presentPhiAlert(configuration) { response in
            if response == .alertFirstButtonReturn { store.delete(id: id) }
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
        // Web pages take dragged files only by URL, not as the file promise above.
        DataRepresentation(exportedContentType: .fileURL) { file in
            try await file.write().dataRepresentation
        }
    }

    /// The share sheet asks for the file several times, blocking the main thread for up to
    /// two seconds each, so this stays off the main actor and writes each edit once.
    private func write() async throws -> URL {
        let folder = ScreenshotMediaStore.exportFolderURL(for: document.id)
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

/// A preview above the Library. The scrim or Escape returns to Media.
struct LibraryMediaPreview: View {
    let store: ScreenshotMediaStore
    /// What previous and next move through: the grid as currently searched.
    let items: [LibraryMediaItem]
    let id: UUID
    let topInset: CGFloat
    let inset: CGFloat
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
    /// Over a whole browser window: clear of the window controls.
    static let windowInset: CGFloat = 36
    static let cornerRadius: CGFloat = 14

    private func color(_ value: ThemedColor) -> Color {
        value.swiftUIColor(theme: theme, appearance: appearance)
    }

    private var selected: LibraryMediaItem? { items.first { $0.id == id } }

    var body: some View {
        ZStack {
            Color.black.opacity(appearance.isDark ? 0.4 : 0.22)
                .contentShape(.rect)
                .onTapGesture(perform: close)
            if let selected {
                panel(selected)
                    .padding(.top, topInset)
                    .padding(inset)
            }
        }
        .onChange(of: selected == nil, initial: true) { _, missing in
            if missing { close() }
        }
        // The preview revision moves with every saved edit, so the preview follows the editor.
        .task(id: LoadKey(id: id, revision: store.item(for: id)?.previewRevision)) {
            let id = id
            guard case .capture = selected else { loaded = nil; return }
            // Decoded here, not lazily on the main thread when drawn: a long page is tens of
            // megapixels, and each edit saved behind the editor reloads it.
            guard let png = await store.flattenedPNG(id: id),
                  let image = await Task.detached(priority: .userInitiated, operation: {
                      ScreenshotImageExport.decode(data: png)
                  }).value else {
                if loaded?.id != id { failedID = id }
                return
            }
            guard !Task.isCancelled else { return }
            let pixelSize = CGSize(width: image.width, height: image.height)
            loaded = Loaded(id: id, image: NSImage(cgImage: image, size: pixelSize), pixelSize: pixelSize)
        }
        .tint(nil)
    }

    private func panel(_ selection: LibraryMediaItem) -> some View {
        VStack(spacing: 0) {
            if #available(macOS 26.0, *) {
                content(selection)
                    .safeAreaBar(edge: .top, spacing: 0) { glassToolbar(selection) }
            } else {
                toolbar(selection)
                content(selection)
            }
            if case .capture(let item) = selection, let url = item.document.sourceURL, !url.isEmpty {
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

    @ViewBuilder
    private func content(_ selection: LibraryMediaItem) -> some View {
        switch selection {
        case .capture(let item):
            stage(item)
        case .file(let file):
            Group {
                if file.isMovie {
                    LocalMoviePreview(url: file.url)
                } else {
                    LocalImagePreview(file: file)
                }
            }
            .id(file.version)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func toolbar(_ selection: LibraryMediaItem) -> some View {
        HStack(spacing: 2) {
            closeButton
            stepButtons
            heading(selection)
                .padding(.leading, 8)
            Spacer(minLength: 16)
            exportButtons(selection)
            primaryButton(selection)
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
    private func glassToolbar(_ selection: LibraryMediaItem) -> some View {
        HStack(spacing: 8) {
            glassGroup { closeButton }
            glassGroup { stepButtons }
            heading(selection)
                .padding(.leading, 4)
            Spacer(minLength: 16)
            glassGroup { exportButtons(selection) }
            glassGroup {
                primaryButton(selection)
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
        toolbarButton(NSLocalizedString("library.media.closePreview", value: "Close", comment: "Library Media - Closes the media preview and returns to the Media grid"),
                      symbol: "xmark", action: close)
    }

    @ViewBuilder
    private var stepButtons: some View {
        let index = items.firstIndex { $0.id == id }
        toolbarButton(NSLocalizedString("library.media.previous", value: "Previous Item", comment: "Library Media - Shows the newer item in the preview"),
                      symbol: "chevron.left") { step(-1) }
            .disabled(index.map { $0 == 0 } ?? true)
        toolbarButton(NSLocalizedString("library.media.next", value: "Next Item", comment: "Library Media - Shows the older item in the preview"),
                      symbol: "chevron.right") { step(1) }
            .disabled(index.map { $0 == items.count - 1 } ?? true)
    }

    @ViewBuilder
    private func exportButtons(_ selection: LibraryMediaItem) -> some View {
        switch selection {
        case .capture(let item):
            LibraryMediaShareLink(item: item, store: store)
                .labelStyle(.iconOnly)
                .help(NSLocalizedString("library.media.share", value: "Share", comment: "Library Media - Shares a saved screenshot with its annotations through the system share menu"))
            toolbarButton(NSLocalizedString("library.media.copyImage", value: "Copy Image", comment: "Library Media - Context menu item to copy a screenshot with its annotations"),
                          symbol: "doc.on.doc") {
                LibraryMediaView.copyImage(item.id, store: store)
            }
        case .file(let file):
            ShareLink(item: file.url)
                .labelStyle(.iconOnly)
            toolbarButton(NSLocalizedString("library.media.reveal", value: "Show in Finder", comment: "Library Media - Reveals a local file in Finder"),
                          symbol: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            }
        }
    }

    @ViewBuilder
    private func primaryButton(_ selection: LibraryMediaItem) -> some View {
        switch selection {
        case .capture(let item):
            Button {
                edit(item.id)
            } label: {
                Label(NSLocalizedString("library.media.edit", value: "Edit", comment: "Library Media - Context menu item to reopen a screenshot in the editor"),
                      systemImage: "pencil")
            }
        case .file(let file):
            Button(NSLocalizedString("library.media.openFile", value: "Open", comment: "Library Media - Opens a local file in its default app")) {
                NSWorkspace.shared.open(file.url)
            }
        }
    }

    @ViewBuilder
    private func heading(_ selection: LibraryMediaItem) -> some View {
        switch selection {
        case .capture(let item):
            heading(item)
        case .file(let file):
            Text(verbatim: file.url.lastPathComponent)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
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

/// Give movies native, interactive playback controls in the Library panel.
private struct LocalMoviePreview: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        PlayerView(player: player)
            .task(id: url) {
                player?.pause()
                player = AVPlayer(url: url)
                player?.play()
            }
            .onDisappear {
                // Library can detach its hosting view without destroying it.
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
            }
    }

    // SwiftUI's VideoPlayer can abort during metadata initialization in the browser.
    private struct PlayerView: NSViewRepresentable {
        let player: AVPlayer?

        func makeNSView(context: Context) -> AVPlayerView {
            let view = AVPlayerView()
            view.controlsStyle = .inline
            view.updatesNowPlayingInfoCenter = false
            return view
        }

        func updateNSView(_ view: AVPlayerView, context: Context) {
            if view.player !== player { view.player = player }
        }
    }
}

private struct LocalImagePreview: NSViewRepresentable {
    let file: LocalMediaFile

    func makeNSView(context: Context) -> QLPreviewView {
        QLPreviewView(frame: .zero, style: .normal)
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if view.previewItem?.previewItemURL != file.url {
            view.previewItem = file.url as NSURL
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}

/// A tile loads only its thumbnail. The original is opened on explicit preview.
private struct LibraryMediaCard: View {
    let item: LibraryMediaItem
    let store: ScreenshotMediaStore

    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance
    @Environment(\.displayScale) private var displayScale
    @State private var preview: NSImage?
    @State private var hovering = false

    private var title: String {
        switch item {
        case .capture(let capture): Self.title(of: capture)
        case .file(let file): file.url.lastPathComponent
        }
    }

    private var revision: AnyHashable {
        switch item {
        case .capture(let capture): AnyHashable(capture.previewRevision)
        case .file(let file): AnyHashable(file.version)
        }
    }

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
                        .clipShape(.rect(cornerRadius: cornerRadius))
                        .shadow(color: .black.opacity(0.14), radius: 5, x: 0, y: 2)
                        .padding(18)
                } else if case .file(let file) = item {
                    Image(systemName: file.version.isDownloaded ? "photo" : "icloud")
                        .font(.title)
                        .themedForeground(.textSecondary)
                }
            }
            .overlay {
                if case .file(let file) = item, file.isMovie {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.white, .black.opacity(0.45))
                        .shadow(radius: 3)
                }
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .task(id: revision) { await loadThumbnail() }
    }

    private var cornerRadius: CGFloat {
        if case .capture(let item) = item, item.document.captureKind == .area { return 0 }
        return 4
    }

    private func loadThumbnail() async {
        switch item {
        case .capture(let capture):
            let url = store.previewURL(for: capture.id)
            let data = await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
            if !Task.isCancelled, let data { preview = NSImage(data: data) }
        case .file(let file):
            preview = nil
            guard file.version.isDownloaded else { return }
            let request = QLThumbnailGenerator.Request(fileAt: file.url, size: CGSize(width: 260, height: 208),
                                                       scale: displayScale, representationTypes: .thumbnail)
            let result = await withTaskCancellationHandler {
                try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            } onCancel: {
                QLThumbnailGenerator.shared.cancel(request)
            }
            if !Task.isCancelled { preview = result?.nsImage }
        }
    }

    static func title(of item: ScreenshotMediaStore.Item) -> String {
        item.document.title.isEmpty
            ? NSLocalizedString("library.media.untitled", value: "Untitled", comment: "Library Media - Title of a screenshot whose page had no title")
            : item.document.title
    }
}
