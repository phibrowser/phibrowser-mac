import AppKit
import CoreTransferable
import UniformTypeIdentifiers
import XCTest
@testable import Phi

@MainActor
final class ScreenshotMediaStoreTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotMediaStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func image(width: Int = 1000, height: Int = 800) -> CGImage {
        let context = ScreenshotSceneRenderer.bitmapContext(width: width, height: height)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 100, y: 100, width: 80, height: 80))
        return context.makeImage()!
    }

    private func png(_ image: CGImage) throws -> Data {
        try ScreenshotImageExport.encode(ScreenshotSnapshot(source: image, annotations: []), format: .png)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func draw(_ model: ScreenshotEditorModel, _ tool: ScreenshotTool, _ a: CGPoint, _ b: CGPoint) {
        model.selectTool(tool); model.beginInteraction(at: a, tolerance: 6); model.continueInteraction(at: b); model.endInteraction()
    }

    func testLegacyItemsMoveToTheFirstAccountOnly() throws {
        let legacy = ScreenshotMediaStore(root: root.appendingPathComponent("Media"))
        let first = ScreenshotMediaStore(root: root.appendingPathComponent("users/first/Media"))
        let second = ScreenshotMediaStore(root: root.appendingPathComponent("users/second/Media"))
        let id = try XCTUnwrap(legacy.add(pngData: Data("legacy".utf8), sourceURL: nil, title: "Legacy", captureKind: .area))
        let existing = try XCTUnwrap(first.add(pngData: Data("existing".utf8), sourceURL: nil, title: "Existing", captureKind: .area))

        ScreenshotMediaStore.adoptLegacyItems(from: legacy.root, into: first.root)
        ScreenshotMediaStore.adoptLegacyItems(from: legacy.root, into: second.root)

        XCTAssertEqual(try Data(contentsOf: first.originalURL(for: id)), Data("legacy".utf8))
        XCTAssertEqual(try Data(contentsOf: first.originalURL(for: existing)), Data("existing".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.root.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.root.path))
    }

    func testNewGuestDoesNotSeeThePreviousGuestsItems() throws {
        let userID = "media-guest-\(UUID().uuidString)"
        let previous = Account(userID: userID)
        let next = Account(userID: userID)
        let target = Account(userID: "media-target-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: previous.userDataStorage)
            try? FileManager.default.removeItem(at: target.userDataStorage)
        }
        let store = ScreenshotMediaStore.store(for: previous)
        XCTAssertNotNil(store.add(pngData: Data("guest".utf8), sourceURL: nil, title: "Guest", captureKind: .area))
        XCTAssertTrue(ScreenshotMediaStore.store(for: previous) === store)

        try ScreenshotMediaStore.moveItems(from: store.root, to: ScreenshotMediaStore.directory(for: target))

        XCTAssertTrue(ScreenshotMediaStore.store(for: next).items.isEmpty)
    }

    /// A data folder that was put back from a copy can hold an item at both places.
    func testAnItemThatIsThereAlreadyDoesNotStopTheMove() throws {
        let source = ScreenshotMediaStore(root: root.appendingPathComponent("source"))
        let target = root.appendingPathComponent("target")
        let same = try XCTUnwrap(source.add(pngData: Data("same".utf8), sourceURL: nil, title: "Same", captureKind: .area))
        let other = try XCTUnwrap(source.add(pngData: Data("other".utf8), sourceURL: nil, title: "Other", captureKind: .area))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source.folderURL(for: same), to: target.appendingPathComponent(same.uuidString))

        try ScreenshotMediaStore.moveItems(from: source.root, to: target)

        let moved = ScreenshotMediaStore(root: target)
        XCTAssertEqual(try Data(contentsOf: moved.originalURL(for: same)), Data("same".utf8))
        XCTAssertEqual(try Data(contentsOf: moved.originalURL(for: other)), Data("other".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.folderURL(for: same).path))
    }

    func testSearchMatchesTitleAndURLAndLimitsPreviewSteps() throws {
        let store = ScreenshotMediaStore(root: root)
        let data = try png(image(width: 10, height: 10))
        let swift = try XCTUnwrap(store.add(pngData: data, sourceURL: "https://example.com/a", title: "Swift Guide", captureKind: .area))
        let other = try XCTUnwrap(store.add(pngData: data, sourceURL: "https://news.test/b", title: "Weather", captureKind: .area))
        let encoded = try XCTUnwrap(store.add(pngData: data, sourceURL: "https://example.com/%E6%9C%88%E5%AD%A3", title: "", captureKind: .fullPage))

        XCTAssertEqual(store.items(matching: " swift ").map(\.id), [swift])
        XCTAssertEqual(store.items(matching: "NEWS.test").map(\.id), [other])
        XCTAssertEqual(store.items(matching: "月季").map(\.id), [encoded])
        XCTAssertEqual(store.items(matching: "  ").count, 3)
        XCTAssertTrue(store.items(matching: "missing").isEmpty)

        let results = store.items(matching: "example.com")
        XCTAssertEqual(Set(results.map(\.id)), [swift, encoded])
        let navigation = LibraryViewModule.NavigationState()
        navigation.mediaPreview = results[0].id
        navigation.stepMediaPreview(by: 1, in: results)
        XCTAssertEqual(navigation.mediaPreview, results[1].id)
        navigation.stepMediaPreview(by: 1, in: results)
        XCTAssertEqual(navigation.mediaPreview, results[1].id)
    }

    func testSharedFileLoadsWhileTheMainThreadIsBlocked() throws {
        let store = ScreenshotMediaStore(root: root)
        let id = try XCTUnwrap(store.add(pngData: try png(image()), sourceURL: nil, title: "Shared", captureKind: .area))
        let document = try XCTUnwrap(store.item(for: id)?.document)
        defer {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
                .appendingPathComponent("MediaExport").appendingPathComponent(id.uuidString))
        }
        let provider = NSItemProvider()
        provider.register(LibraryMediaFile(document: document, store: store))
        // The share sheet waits for the file on the main thread and gives up after two seconds.
        for _ in 0..<2 {
            let loaded = DispatchSemaphore(value: 0)
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.png.identifier) { url, _ in
                if url != nil { loaded.signal() }
            }
            XCTAssertEqual(loaded.wait(timeout: .now() + 2), .success)
        }
    }

    func testAddWritesSourceDocumentAndOriginal() async throws {
        let store = ScreenshotMediaStore(root: root)
        let data = try png(image())
        let id = try XCTUnwrap(store.add(pngData: data, sourceURL: "https://example.com/a", title: "Example", captureKind: .area))

        let document = try ScreenshotMediaStore.decode(Data(contentsOf: store.documentURL(for: id)))
        XCTAssertEqual(document.sourceURL, "https://example.com/a")
        XCTAssertEqual(document.title, "Example")
        XCTAssertEqual(document.captureKind, .area)
        XCTAssertNil(document.crop)
        XCTAssertTrue(document.annotations.isEmpty)
        XCTAssertEqual(store.items.map(\.id), [id])
        XCTAssertEqual(try Data(contentsOf: store.originalURL(for: id)), data)

        store.scheduleInitialPreview(id: id, source: image())
        await waitUntil { store.item(for: id)?.previewRevision == 1 }
        let preview = try XCTUnwrap(ScreenshotImageExport.decode(data: Data(contentsOf: store.previewURL(for: id))))
        XCTAssertEqual(preview.width, ScreenshotMediaStore.previewMaxDimension)
        XCTAssertEqual(preview.height, 640)
    }

    func testTallCaptureThumbnailKeepsItsAspectRatio() async throws {
        let store = ScreenshotMediaStore(root: root)
        let tall = image(width: 1000, height: 6000)
        let id = try XCTUnwrap(store.add(pngData: try png(tall), sourceURL: nil, title: "", captureKind: .fullPage))
        store.scheduleInitialPreview(id: id, source: tall)
        await waitUntil { store.item(for: id)?.previewRevision == 1 }
        let preview = try XCTUnwrap(ScreenshotImageExport.decode(data: Data(contentsOf: store.previewURL(for: id))))
        XCTAssertEqual(preview.width, 133)
        XCTAssertEqual(preview.height, 800)
    }

    func testCaptureWhoseEditorDidNotOpenStillGetsAPreview() async throws {
        let store = ScreenshotMediaStore(root: root)
        let id = try XCTUnwrap(store.add(pngData: try png(image()), sourceURL: nil, title: "", captureKind: .fullPage))
        store.renderMissingPreview(id: id)
        await waitUntil { store.item(for: id)?.previewRevision == 1 }
        XCTAssertNotNil(ScreenshotImageExport.decode(data: try Data(contentsOf: store.previewURL(for: id))))
    }

    func testPreviewMissingTheLastEditIsRenderedAgainOnLoad() async throws {
        let store = ScreenshotMediaStore(root: root)
        let original = image()
        let id = try XCTUnwrap(store.add(pngData: try png(original), sourceURL: nil, title: "", captureKind: .area))
        let annotation = ScreenshotAnnotation(kind: .rectangle, frame: CGRect(x: 10, y: 10, width: 50, height: 50))
        XCTAssertTrue(store.save(id: id, crop: nil, snapshot: ScreenshotSnapshot(source: original, annotations: [annotation])))
        await waitUntil { store.item(for: id)?.previewRevision == 1 }

        let current = ScreenshotMediaStore(root: root)
        current.loadIfNeeded()
        await waitUntil { current.isLoaded }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(current.item(for: id)?.previewRevision, 0)

        // A preview left from an earlier edit, as after a quit during rendering.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                              ofItemAtPath: store.previewURL(for: id).path)
        let stale = ScreenshotMediaStore(root: root)
        stale.loadIfNeeded()
        await waitUntil { stale.item(for: id)?.previewRevision == 1 }
        XCTAssertEqual(stale.item(for: id)?.previewRevision, 1)
    }

    func testEachEditStoresTheFlattenedImage() async throws {
        let store = ScreenshotMediaStore(root: root)
        let original = image()
        let data = try png(original)
        let id = try XCTUnwrap(store.add(pngData: data, sourceURL: nil, title: "", captureKind: .area))
        store.scheduleInitialPreview(id: id, source: original)
        await waitUntil { store.item(for: id)?.previewRevision == 1 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.flattenedURL(for: id).path))
        let unedited = await store.flattenedPNG(id: id)
        XCTAssertEqual(unedited, data)

        let crop = CGRect(x: 0, y: 0, width: 400, height: 300)
        let snapshot = ScreenshotSnapshot(source: try XCTUnwrap(original.cropping(to: crop)), annotations: [
            ScreenshotAnnotation(kind: .rectangle, frame: CGRect(x: 10, y: 10, width: 50, height: 50))])
        XCTAssertTrue(store.save(id: id, crop: crop, snapshot: snapshot))
        await waitUntil { store.item(for: id)?.previewRevision == 2 }
        let stored = try Data(contentsOf: store.flattenedURL(for: id))
        XCTAssertEqual(stored, try ScreenshotImageExport.encode(snapshot, format: .png))

        // Sharing reads the stored file; with the original gone it could not have been rendered.
        let originalURL = store.originalURL(for: id)
        let aside = root.appendingPathComponent("aside.png")
        try FileManager.default.moveItem(at: originalURL, to: aside)
        let shared = await store.flattenedPNG(id: id)
        XCTAssertEqual(shared, stored)
        try FileManager.default.moveItem(at: aside, to: originalURL)

        // Undoing every edit leaves only the original.
        XCTAssertTrue(store.save(id: id, crop: nil, snapshot: ScreenshotSnapshot(source: original, annotations: [])))
        await waitUntil { store.item(for: id)?.previewRevision == 3 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.flattenedURL(for: id).path))
    }

    func testStaleFlattenedImageIsNeverSharedAndIsRenderedAgainOnLoad() async throws {
        let store = ScreenshotMediaStore(root: root)
        let original = image()
        let id = try XCTUnwrap(store.add(pngData: try png(original), sourceURL: nil, title: "", captureKind: .area))
        let snapshot = ScreenshotSnapshot(source: original, annotations: [
            ScreenshotAnnotation(kind: .mosaic, frame: CGRect(x: 10, y: 10, width: 200, height: 200))])
        XCTAssertTrue(store.save(id: id, crop: nil, snapshot: snapshot))
        await waitUntil { store.item(for: id)?.previewRevision == 1 }
        let expected = try Data(contentsOf: store.flattenedURL(for: id))

        // An image left from before the mosaic, as after a quit during rendering.
        let url = store.flattenedURL(for: id)
        try png(original).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: url.path)
        let shared = await store.flattenedPNG(id: id)
        XCTAssertEqual(shared, expected)

        let reloaded = ScreenshotMediaStore(root: root)
        reloaded.loadIfNeeded()
        await waitUntil { reloaded.item(for: id)?.previewRevision == 1 }
        XCTAssertEqual(try Data(contentsOf: url), expected)
    }

    func testReopenedDocumentKeepsCropAndEditableAnnotations() async throws {
        let store = ScreenshotMediaStore(root: root)
        let original = image()
        let id = try XCTUnwrap(store.add(pngData: try png(original), sourceURL: nil, title: "", captureKind: .fullPage))

        let model = ScreenshotEditorModel(canvas: original)
        model.selectTool(.crop); model.beginInteraction(at: CGPoint(x: 50, y: 40), tolerance: 6)
        model.continueInteraction(at: CGPoint(x: 650, y: 540)); model.endInteraction()
        model.cropToSelection()
        model.selectTool(.crop); model.beginInteraction(at: CGPoint(x: 10, y: 20), tolerance: 6)
        model.continueInteraction(at: CGPoint(x: 410, y: 320)); model.endInteraction()
        model.cropToSelection()
        XCTAssertEqual(model.crop, CGRect(x: 60, y: 60, width: 400, height: 300))
        draw(model, .rectangle, CGPoint(x: 20, y: 20), CGPoint(x: 120, y: 90))
        XCTAssertTrue(store.save(id: id, crop: model.crop, snapshot: model.snapshot()))

        let reloaded = ScreenshotMediaStore(root: root)
        reloaded.loadIfNeeded()
        await waitUntil { reloaded.isLoaded }
        let opened = await reloaded.loadEditableImage(id: id)
        let document = try XCTUnwrap(opened?.document)
        let canvas = try XCTUnwrap(opened?.canvas)
        let reopened = ScreenshotEditorModel(canvas: canvas, crop: document.crop, annotations: document.annotations)
        XCTAssertEqual(reopened.width, 400); XCTAssertEqual(reopened.height, 300)
        XCTAssertEqual(reopened.annotations, model.annotations)

        // Each retained annotation can still be removed after reopening.
        reopened.select(reopened.annotations.first?.id)
        reopened.deleteSelection()
        XCTAssertTrue(reopened.annotations.isEmpty)
        reopened.undo()
        XCTAssertEqual(reopened.annotations, model.annotations)
    }

    func testUndoingCropRestoresItsOffsetInTheOriginal() {
        let model = ScreenshotEditorModel(canvas: image())
        model.selectTool(.crop); model.beginInteraction(at: CGPoint(x: 100, y: 100), tolerance: 6)
        model.continueInteraction(at: CGPoint(x: 500, y: 500)); model.endInteraction()
        model.cropToSelection()
        XCTAssertEqual(model.crop, CGRect(x: 100, y: 100, width: 400, height: 400))
        model.undo()
        XCTAssertNil(model.crop)
        model.redo()
        XCTAssertEqual(model.crop, CGRect(x: 100, y: 100, width: 400, height: 400))
    }

    func testEditorSavesEachCommittedEditWithoutAskingToDiscard() async throws {
        let store = ScreenshotMediaStore(root: root)
        let original = image()
        let id = try XCTUnwrap(store.add(pngData: try png(original), sourceURL: "https://example.com", title: "Example", captureKind: .area))
        let editor = ScreenshotEditorWindowController(canvas: original, fileName: "Example.png",
                                                      media: store.item(for: id)?.document, mediaStore: store)
        defer { editor.close() }

        draw(editor.model, .arrow, CGPoint(x: 10, y: 10), CGPoint(x: 200, y: 200))
        let saved = try ScreenshotMediaStore.decode(Data(contentsOf: store.documentURL(for: id)))
        XCTAssertEqual(saved.annotations, editor.model.annotations)
        XCTAssertEqual(saved.annotations.count, 1)
        XCTAssertFalse(editor.requiresTerminationReview)

        editor.model.commitText("Note", frame: CGRect(x: 300, y: 300, width: 120, height: 40))
        editor.commitEdits()
        XCTAssertEqual(try ScreenshotMediaStore.decode(Data(contentsOf: store.documentURL(for: id))).annotations.count, 2)
        XCTAssertFalse(editor.requiresTerminationReview)
    }

    func testEditorWithoutMediaStillAsksBeforeDiscarding() {
        let editor = ScreenshotEditorWindowController(canvas: image(), fileName: "Example.png")
        defer { editor.close() }
        draw(editor.model, .arrow, CGPoint(x: 10, y: 10), CGPoint(x: 200, y: 200))
        XCTAssertTrue(editor.requiresTerminationReview)
    }

    func testDeletedItemIsNotRecreatedBySave() async throws {
        let store = ScreenshotMediaStore(root: root)
        let id = try XCTUnwrap(store.add(pngData: try png(image()), sourceURL: nil, title: "", captureKind: .area))
        store.delete(id: id)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folderURL(for: id).path))
        XCTAssertFalse(store.save(id: id, crop: nil, snapshot: ScreenshotSnapshot(source: image(), annotations: [])))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folderURL(for: id).path))
        await waitUntil { (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty == true }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testDeleteRemovesSharedCopies() async throws {
        let store = ScreenshotMediaStore(root: root)
        let id = try XCTUnwrap(store.add(pngData: try png(image()), sourceURL: nil, title: "", captureKind: .area))
        let export = ScreenshotMediaStore.exportFolderURL(for: id)
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        try Data([1]).write(to: export.appendingPathComponent("Screenshot.png"))
        store.delete(id: id)
        await waitUntil { !FileManager.default.fileExists(atPath: export.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
    }

    func testAnnotationsWithMissingFieldsDecodeWithDefaults() throws {
        let json = #"{"kind":"rectangle","frame":[[1,2],[3,4]]}"#
        let annotation = try JSONDecoder().decode(ScreenshotAnnotation.self, from: Data(json.utf8))
        XCTAssertEqual(annotation.kind, .rectangle)
        XCTAssertEqual(annotation.frame, CGRect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(annotation.style, ScreenshotAnnotationStyle())
        XCTAssertTrue(annotation.points.isEmpty)

        let style = try JSONDecoder().decode(ScreenshotAnnotationStyle.self, from: Data(#"{"width":7}"#.utf8))
        XCTAssertEqual(style.width, 7)
        XCTAssertEqual(style.color, ScreenshotColor.red)
    }

    func testLoadSkipsFoldersWithoutAnOriginal() async throws {
        let store = ScreenshotMediaStore(root: root)
        _ = try XCTUnwrap(store.add(pngData: try png(image()), sourceURL: nil, title: "Kept", captureKind: .area))
        let broken = try XCTUnwrap(store.add(pngData: try png(image()), sourceURL: nil, title: "Broken", captureKind: .area))
        try FileManager.default.removeItem(at: store.originalURL(for: broken))
        // A delete interrupted by a quit leaves its folder moved aside.
        let interrupted = root.appendingPathComponent(".\(UUID().uuidString).deleted", isDirectory: true)
        try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: true)

        let reloaded = ScreenshotMediaStore(root: root)
        reloaded.loadIfNeeded()
        await waitUntil { reloaded.isLoaded }
        XCTAssertEqual(reloaded.items.map(\.document.title), ["Kept"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
    }
}
