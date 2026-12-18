// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import Foundation
import Observation

/// The editable record of a screenshot kept in Media. Annotations stay retained
/// objects in the cropped source's pixel space, so a reopened screenshot can be edited again.
struct ScreenshotMediaDocument: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum CaptureKind: String, Codable, Sendable { case fullPage, area }

    var version = Self.currentVersion
    var id: UUID
    var createdAt: Date
    var modifiedAt: Date
    var sourceURL: String?
    var title: String
    var captureKind: CaptureKind
    /// The kept region of `original.png`, in its pixels; nil when uncropped.
    var crop: CGRect?
    var annotations: [ScreenshotAnnotation] = []
}

/// Media keeps each screenshot as a folder in Phi's data directory:
///
///     <id>/original.png    the capture as taken, never rewritten
///     <id>/document.json   source page, crop and annotations
///     <id>/thumbnail.png   the whole flattened image, scaled down for the Library grid
///
/// The original never leaves Phi: copying or exporting always flattens it, so a
/// mosaic cannot be undone by whoever receives the image.
@MainActor @Observable
final class ScreenshotMediaStore {
    static let shared = ScreenshotMediaStore(
        root: URL(fileURLWithPath: FileSystemUtils.phiBrowserDataDirectory(), isDirectory: true)
            .appendingPathComponent("Media", isDirectory: true))

    struct Item: Identifiable, Equatable {
        var document: ScreenshotMediaDocument
        /// Bumped whenever thumbnail.png is rewritten, so the grid reloads it.
        var previewRevision = 0
        var id: UUID { document.id }

        /// Also matches the decoded URL, which is the form the preview shows.
        func matches(_ query: String) -> Bool {
            [document.title, document.sourceURL, document.sourceURL?.removingPercentEncoding]
                .contains { $0?.localizedStandardContains(query) == true }
        }
    }

    /// Newest first.
    private(set) var items: [Item] = []
    private(set) var isLoaded = false
    let root: URL
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// The newest snapshot waiting per item, with the `modifiedAt` of the document it shows.
    @ObservationIgnored private var pendingPreviews: [UUID: (snapshot: ScreenshotSnapshot, documentDate: Date)] = [:]
    @ObservationIgnored private var previewWorkers: Set<UUID> = []

    nonisolated static let previewMaxDimension = 800

    init(root: URL) {
        self.root = root
    }

    nonisolated func folderURL(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    nonisolated func originalURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("original.png") }
    nonisolated func documentURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("document.json") }
    nonisolated func previewURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("thumbnail.png") }

    func item(for id: UUID) -> Item? { items.first { $0.id == id } }

    func items(matching query: String) -> [Item] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? items : items.filter { $0.matches(query) }
    }

    func loadIfNeeded() {
        guard loadTask == nil else { return }
        let root = root
        loadTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { Self.readItems(in: root) }.value
            guard let self else { return }
            // Keep captures added while the folder was being read.
            let known = Set(items.map(\.id))
            items = (items + loaded.filter { !known.contains($0.document.id) }.map { Item(document: $0.document) })
                .sorted { $0.document.createdAt > $1.document.createdAt }
            isLoaded = true
            for entry in loaded where entry.needsPreview && !known.contains(entry.document.id) {
                regeneratePreview(for: entry.document)
            }
        }
    }

    /// Records a new capture. Both files are written before returning, so an
    /// immediate quit or a following edit always finds a complete item.
    @discardableResult
    func add(pngData: Data, sourceURL: String?, title: String, captureKind: ScreenshotMediaDocument.CaptureKind,
             date: Date = Date()) -> UUID? {
        let document = ScreenshotMediaDocument(id: UUID(), createdAt: date, modifiedAt: date, sourceURL: sourceURL,
                                               title: title, captureKind: captureKind)
        do {
            try FileManager.default.createDirectory(at: folderURL(for: document.id), withIntermediateDirectories: true)
            try pngData.write(to: originalURL(for: document.id), options: .atomic)
            try Self.encode(document).write(to: documentURL(for: document.id), options: .atomic)
        } catch {
            AppLogError("[ScreenshotMedia] Failed to create item: \(error)")
            try? FileManager.default.removeItem(at: folderURL(for: document.id))
            return nil
        }
        items.insert(Item(document: document), at: 0)
        return document.id
    }

    /// The first thumbnail, rendered from the bitmap the editor already decoded.
    func scheduleInitialPreview(id: UUID, source: CGImage) {
        guard let document = item(for: id)?.document, document.modifiedAt == document.createdAt else { return }
        schedulePreview(for: id, snapshot: ScreenshotSnapshot(source: source, annotations: []), documentDate: document.modifiedAt)
    }

    /// For a capture whose editor did not open, as when its window left the screen while capturing.
    func renderMissingPreview(id: UUID) {
        guard let document = item(for: id)?.document else { return }
        regeneratePreview(for: document)
    }

    /// Writes the editable state synchronously so it survives an immediate quit.
    @discardableResult
    func save(id: UUID, crop: CGRect?, snapshot: ScreenshotSnapshot, date: Date = Date()) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        var document = items[index].document
        document.crop = crop
        document.annotations = snapshot.annotations
        document.modifiedAt = date
        do {
            try Self.encode(document).write(to: documentURL(for: id), options: .atomic)
        } catch {
            AppLogError("[ScreenshotMedia] Failed to save \(id): \(error)")
            return false
        }
        items[index].document = document
        schedulePreview(for: id, snapshot: snapshot, documentDate: date)
        return true
    }

    /// Moving the folder aside takes effect at once, so a quit cannot bring the item back
    /// and a preview still rendering cannot write into it; the files are removed afterwards.
    func delete(id: UUID) {
        items.removeAll { $0.id == id }
        pendingPreviews[id] = nil
        let trash = root.appendingPathComponent(".\(id.uuidString)\(Self.deletedSuffix)", isDirectory: true)
        do {
            try FileManager.default.moveItem(at: folderURL(for: id), to: trash)
        } catch {
            AppLogError("[ScreenshotMedia] Failed to delete \(id): \(error)")
            return
        }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: trash) }
    }

    /// The original capture with the saved crop and annotations, decoded off the main thread.
    func loadEditableImage(id: UUID) async -> (canvas: CGImage, document: ScreenshotMediaDocument)? {
        guard let document = item(for: id)?.document else { return nil }
        let url = originalURL(for: id)
        let canvas = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return ScreenshotImageExport.decode(data: data)
        }.value
        guard let canvas else {
            AppLogError("[ScreenshotMedia] Failed to read original of \(id)")
            return nil
        }
        return (canvas, document)
    }

    /// The flattened image at full resolution, as copying or dragging out shares it.
    func flattenedPNG(id: UUID) async -> Data? {
        guard let loaded = await loadEditableImage(id: id) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let source = loaded.document.crop.flatMap { loaded.canvas.cropping(to: $0) } ?? loaded.canvas
            return try? ScreenshotImageExport.encode(ScreenshotSnapshot(source: source, annotations: loaded.document.annotations), format: .png)
        }.value
    }

    /// Renders the newest pending snapshot per item; older ones are skipped.
    private func schedulePreview(for id: UUID, snapshot: ScreenshotSnapshot, documentDate: Date) {
        pendingPreviews[id] = (snapshot, documentDate)
        guard previewWorkers.insert(id).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            while let next = pendingPreviews.removeValue(forKey: id), item(for: id) != nil {
                let url = previewURL(for: id)
                let written = await Task.detached(priority: .utility) {
                    Self.writePreview(next.snapshot, documentDate: next.documentDate, to: url)
                }.value
                if written, let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].previewRevision += 1
                }
            }
            previewWorkers.remove(id)
        }
    }

    private func regeneratePreview(for document: ScreenshotMediaDocument) {
        let url = originalURL(for: document.id)
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) { () -> ScreenshotSnapshot? in
                guard let data = try? Data(contentsOf: url), let canvas = ScreenshotImageExport.decode(data: data) else { return nil }
                let source = document.crop.flatMap { canvas.cropping(to: $0) } ?? canvas
                return ScreenshotSnapshot(source: source, annotations: document.annotations)
            }.value
            // An edit saved while decoding has already scheduled a newer preview.
            guard let self, let snapshot, self.item(for: document.id)?.document.modifiedAt == document.modifiedAt else { return }
            self.schedulePreview(for: document.id, snapshot: snapshot, documentDate: document.modifiedAt)
        }
    }

    /// The thumbnail's modification date records the document it shows.
    nonisolated private static func writePreview(_ snapshot: ScreenshotSnapshot, documentDate: Date, to url: URL) -> Bool {
        do {
            let image = try ScreenshotImageExport.composite(snapshot, maxDimension: previewMaxDimension)
            try ScreenshotImageExport.encode(ScreenshotSnapshot(source: image, annotations: []), format: .png)
                .write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: documentDate], ofItemAtPath: url.path)
            return true
        } catch {
            AppLogError("[ScreenshotMedia] Failed to write preview: \(error)")
            return false
        }
    }

    nonisolated private static let deletedSuffix = ".deleted"
    /// Milliseconds let a preview's modification date identify the edit it shows.
    nonisolated private static let dateFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    nonisolated static func encode(_ document: ScreenshotMediaDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(dateFormat))
        }
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }

    nonisolated static func decode(_ data: Data) throws -> ScreenshotMediaDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try dateFormat.parse(decoder.singleValueContainer().decode(String.self))
        }
        return try decoder.decode(ScreenshotMediaDocument.self, from: data)
    }

    private struct LoadedEntry: Sendable {
        let document: ScreenshotMediaDocument
        let needsPreview: Bool
    }

    nonisolated private static func readItems(in root: URL) -> [LoadedEntry] {
        let fileManager = FileManager.default
        guard let folders = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return folders.compactMap { folder in
            // Finish a delete that a quit interrupted.
            if folder.lastPathComponent.hasSuffix(deletedSuffix) {
                try? fileManager.removeItem(at: folder)
                return nil
            }
            guard !folder.lastPathComponent.hasPrefix(".") else { return nil }
            let documentURL = folder.appendingPathComponent("document.json")
            let originalURL = folder.appendingPathComponent("original.png")
            guard fileManager.fileExists(atPath: originalURL.path),
                  let data = try? Data(contentsOf: documentURL) else { return nil }
            let document: ScreenshotMediaDocument
            do {
                document = try decode(data)
            } catch {
                AppLogWarn("[ScreenshotMedia] Skipping unreadable \(folder.lastPathComponent): \(error)")
                return nil
            }
            let previewURL = folder.appendingPathComponent("thumbnail.png")
            let isCurrent = modificationDate(previewURL).map { abs($0.timeIntervalSince(document.modifiedAt)) < 0.002 } ?? false
            // A stale preview may still show content a later mosaic covers.
            if !isCurrent { try? fileManager.removeItem(at: previewURL) }
            return LoadedEntry(document: document, needsPreview: !isCurrent)
        }
    }

    nonisolated private static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
