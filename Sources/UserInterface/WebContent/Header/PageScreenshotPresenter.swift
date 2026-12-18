// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import PostHog
import UniformTypeIdentifiers

/// Presents export UI for the exact image copied by the screenshot service.
@MainActor
enum PageScreenshotPresenter {
    nonisolated static func suggestedFileName(title: String) -> String {
        let fallback = NSLocalizedString("browser.screenshot.fileName", value: "Screenshot",
                                         comment: "Screenshot - Fallback PNG file name when the page title is empty or unusable")
        let base = ReaderExportService.sanitizedBaseName(title: title, fallbackName: fallback)
        return "\(base).png"
    }

    static func showCopied(
        pngData: Data, title: String, windowId: Int, area: Bool = false,
        toastCenter: OverlayToastCenter = .shared,
        save: @escaping @MainActor (Data, String, Int) -> Void = savePNG
    ) {
        PostHogSDK.shared.capture(area ? "page_area_screenshot_captured" : "full_page_screenshot_captured")
        let fileName = suggestedFileName(title: title)
        let action = OverlayToastAction(
            title: NSLocalizedString("browser.screenshot.saveAction", value: "Save",
                                     comment: "Screenshot - Button on the copied screenshot toast to save the PNG to a file"),
            isBordered: true,
            handler: { save(pngData, fileName, windowId) })
        toastCenter.show(
            title: area ? NSLocalizedString("browser.screenshot.areaCopied", value: "Area screenshot copied",
                                           comment: "Screenshot - Success after copying a selected page area") : NSLocalizedString("browser.screenshot.copied", value: "Full page screenshot copied",
                                     comment: "Screenshot - Success toast after copying the PNG to the clipboard"),
            duration: 6, in: .windowId(windowId), action: action)
    }

    static func edit(pngData: Data, title: String, windowId: Int, mediaID: UUID? = nil) {
        guard let owner = BrowserWindowControllersManager.shared.controller(for: windowId),
              owner.isPresentedOrLegacy, let parent = owner.window,
              parent.isVisible, !parent.isMiniaturized else {
            if let mediaID { ScreenshotMediaStore.shared.renderMissingPreview(id: mediaID) }
            return
        }
        if let mediaID { openingMediaIDs.insert(mediaID) }
        Task { @MainActor [weak owner, weak parent] in
            defer { if let mediaID { openingMediaIDs.remove(mediaID) } }
            let bitmap = await Task.detached(priority: .userInitiated) { ScreenshotImageExport.decode(data: pngData) }.value
            if let mediaID, let bitmap { ScreenshotMediaStore.shared.scheduleInitialPreview(id: mediaID, source: bitmap) }
            // Decoding can outlive a browser close or a Space leaving the shared shell.
            guard let owner, let parent, owner.window === parent, owner.isPresentedOrLegacy,
                  parent.isVisible, !parent.isMiniaturized else { return }
            guard let bitmap else {
                OverlayToastCenter.shared.show(
                    title: NSLocalizedString("browser.screenshot.editFailed", value: "This screenshot is too large to edit. You can still save the original PNG.",
                                             comment: "Screenshot - Editing failed because the image exceeds the editor's safe size limit"),
                    duration: 8, in: .windowId(windowId), action: OverlayToastAction(
                        title: NSLocalizedString("browser.screenshot.saveAction", value: "Save",
                                                 comment: "Screenshot - Button on the copied screenshot toast to save the PNG to a file"),
                        isBordered: true,
                        handler: { savePNG(pngData, suggestedFileName(title: title), windowId) }))
                return
            }
            let media = mediaID.flatMap { ScreenshotMediaStore.shared.item(for: $0)?.document }
            // Reopening an existing item must not announce it as a new capture.
            showEditor(canvas: bitmap, title: title, parent: parent, media: media) { [weak owner] snapshot in
                guard let owner = owner as? SpaceSessionWindowController else { return }
                Task { [weak owner] in
                    let thumbnail = await Task.detached(priority: .userInitiated) {
                        try? ScreenshotImageExport.composite(snapshot, maxDimension: 192)
                    }.value
                    if let thumbnail { owner?.showLibraryCapture(thumbnail) }
                }
            }
        }
    }

    /// Media items being decoded for an editor; one document never gets two editors.
    private static var openingMediaIDs: Set<UUID> = []

    /// Reopens a Media screenshot over the Library in `parent`; `onShow` is skipped when it is already open elsewhere.
    static func openMedia(id: UUID, parent: NSWindow, placement: ScreenshotEditorWindowController.CardPlacement,
                          onShow: @escaping () -> Void) {
        if let open = NSApp.windows.lazy.compactMap({ $0.windowController as? ScreenshotEditorWindowController })
            .first(where: { $0.mediaID == id }) {
            open.bringToFront()
            return
        }
        guard openingMediaIDs.insert(id).inserted else { return }
        Task { @MainActor [weak parent] in
            defer { openingMediaIDs.remove(id) }
            guard let loaded = await ScreenshotMediaStore.shared.loadEditableImage(id: id) else {
                OverlayToastCenter.shared.show(
                    title: NSLocalizedString("library.media.openFailed", value: "This screenshot could not be opened.",
                                             comment: "Library Media - Toast when a saved screenshot's image cannot be read"),
                    in: .activeWindow)
                return
            }
            // Decoding can outlive the Library.
            guard let parent, parent.isVisible, !parent.isMiniaturized else { return }
            showEditor(canvas: loaded.canvas, title: loaded.document.title, parent: parent, placement: placement,
                       media: loaded.document)
            onShow()
        }
    }

    private static func showEditor(canvas: CGImage, title: String, parent: NSWindow,
                                   placement: ScreenshotEditorWindowController.CardPlacement? = nil,
                                   media: ScreenshotMediaDocument?, onSavedMediaClose: ((ScreenshotSnapshot) -> Void)? = nil) {
        let editor = ScreenshotEditorWindowController(canvas: canvas, fileName: suggestedFileName(title: title),
                                                      parent: parent, placement: placement, media: media)
        editor.onSavedMediaClose = onSavedMediaClose
        editor.onExported = { [width = editor.model.width, height = editor.model.height,
                               count = editor.model.annotations.count] snapshot in
            if snapshot.annotations.count != count || snapshot.width != width || snapshot.height != height {
                PostHogSDK.shared.capture("edited_screenshot_saved")
            }
        }
        editor.showWindow(nil)
    }

    private static func savePNG(_ pngData: Data, _ fileName: String, _ windowId: Int) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try await Task.detached {
                        try pngData.write(to: url, options: .atomic)
                    }.value
                } catch {
                    AppLogError("[Screenshot] PNG export failed: \(error)")
                    OverlayToastCenter.shared.show(
                        title: NSLocalizedString("browser.screenshot.saveFailed", value: "Could not save the screenshot",
                                                 comment: "Screenshot - Error toast when writing the selected PNG file fails"),
                        in: .windowId(windowId))
                }
            }
        }
        if let window = BrowserWindowControllersManager.shared.controller(for: windowId)?.window,
           window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}
