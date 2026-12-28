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

    var isEdited: Bool { crop != nil || !annotations.isEmpty }
}

/// Media keeps each screenshot as a folder in the account's data directory, `users/<sub>/Media`:
///
///     <id>/original.png    the capture as taken, never rewritten
///     <id>/document.json   source page, crop and annotations
///     <id>/flattened.png   the edited image at full resolution; absent while there are no edits
///     <id>/thumbnail.png   the whole flattened image, scaled down for the Library grid
///
/// The last two are rendered in the background after each edit. Once edited, the original
/// never leaves Phi: copying or exporting uses the flattened image, so a mosaic cannot be
/// undone by whoever receives it.
@MainActor @Observable
final class ScreenshotMediaStore {
    /// The store of the account whose data the browser shows; the default account in Guest Mode.
    /// While no account is available, as during sign-out, it stays on the previous one so a
    /// late capture is not saved for someone else.
    static var shared: ScreenshotMediaStore {
        guard let account = AccountController.shared.localDataAccount else {
            return current ?? ScreenshotMediaStore(root: directory(for: AccountController.defaultAccount), sources: sharedSources)
        }
        return store(for: account)
    }
    private static var current: ScreenshotMediaStore?
    private static weak var currentAccount: Account?

    /// Compares instances, not IDs: every guest has the same ID, and a new one must not
    /// get the items the previous guest took along when signing in.
    static func store(for account: Account) -> ScreenshotMediaStore {
        if let current, currentAccount === account { return current }
        let root = directory(for: account)
        adoptLegacyItems(from: legacyDirectory, into: root)
        let store = ScreenshotMediaStore(root: root, sources: sharedSources)
        current = store
        currentAccount = account
        return store
    }

    /// Moves the items of `sourceRoot` into the account's store and shows them
    /// where that store is loaded already.
    static func takeItems(from sourceRoot: URL, for account: Account) throws {
        defer {
            if let current, currentAccount === account, current.loadTask != nil {
                current.loadTask = nil
                current.loadIfNeeded()
            }
        }
        try moveItems(from: sourceRoot, to: directory(for: account))
    }

    /// The chosen folders are an app-wide preference, so every account's store shares them.
    private static let sharedSources = LibraryMediaSources()

    nonisolated static func directory(for account: Account) -> URL {
        account.userDataStorage.appendingPathComponent("Media", isDirectory: true)
    }

    /// Where early Canary builds kept the screenshots of all accounts together.
    private static var legacyDirectory: URL {
        URL(fileURLWithPath: FileSystemUtils.phiBrowserDataDirectory(), isDirectory: true)
            .appendingPathComponent("Media", isDirectory: true)
    }

    /// Those screenshots do not record an account, so the first one to use Media gets them all.
    static func adoptLegacyItems(from legacyRoot: URL, into root: URL) {
        guard FileManager.default.fileExists(atPath: legacyRoot.path) else { return }
        do {
            try moveItems(from: legacyRoot, to: root)
            // Only hidden leftovers, such as interrupted deletes, are still inside.
            try FileManager.default.removeItem(at: legacyRoot)
            AppLogInfo("[ScreenshotMedia] Moved shared screenshots to the current account")
        } catch {
            AppLogError("[ScreenshotMedia] Failed to move shared screenshots: \(error)")
        }
    }

    /// Moves every screenshot folder, keeping those already in `targetRoot`.
    /// One that is there already with the same content is not moved again.
    nonisolated static func moveItems(from sourceRoot: URL, to targetRoot: URL) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sourceRoot.path) else { return }
        try fileManager.createDirectory(at: targetRoot, withIntermediateDirectories: true)
        for folder in try fileManager.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: nil,
                                                          options: .skipsHiddenFiles) {
            let target = targetRoot.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            if fileManager.contentsEqual(atPath: folder.path, andPath: target.path) {
                try fileManager.removeItem(at: folder)
            } else {
                try fileManager.moveItem(at: folder, to: target)
            }
        }
    }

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
    let sources: LibraryMediaSources
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// The newest snapshot waiting per item, with the document it shows.
    @ObservationIgnored private var pendingPreviews: [UUID: (snapshot: ScreenshotSnapshot, document: ScreenshotMediaDocument)] = [:]
    @ObservationIgnored private var previewWorkers: Set<UUID> = []

    nonisolated static let previewMaxDimension = 800

    init(root: URL, sources: LibraryMediaSources? = nil) {
        self.root = root
        self.sources = sources ?? LibraryMediaSources()
    }

    nonisolated func folderURL(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    nonisolated func originalURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("original.png") }
    nonisolated func documentURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("document.json") }
    nonisolated func flattenedURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("flattened.png") }
    nonisolated func previewURL(for id: UUID) -> URL { folderURL(for: id).appendingPathComponent("thumbnail.png") }
    /// Where dragging or sharing writes the flattened copy that other apps receive.
    nonisolated static func exportFolderURL(for id: UUID) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaExport", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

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
        schedulePreview(of: document, snapshot: ScreenshotSnapshot(source: source, annotations: []))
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
        schedulePreview(of: document, snapshot: snapshot)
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
        let export = Self.exportFolderURL(for: id)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: trash)
            try? FileManager.default.removeItem(at: export)
        }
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
        guard let document = item(for: id)?.document else { return nil }
        return await flattenedPNG(of: document)
    }

    /// Reads the stored image, rendering it only when the background has not caught up with the edit.
    /// Never touches the main actor: the share sheet blocks the main thread while it waits for the file.
    nonisolated func flattenedPNG(of document: ScreenshotMediaDocument) async -> Data? {
        guard document.isEdited else { return try? Data(contentsOf: originalURL(for: document.id)) }
        let stored = flattenedURL(for: document.id)
        if Self.isFile(stored, currentFor: document), let png = try? Data(contentsOf: stored) { return png }
        guard let data = try? Data(contentsOf: originalURL(for: document.id)),
              let canvas = ScreenshotImageExport.decode(data: data) else {
            AppLogError("[ScreenshotMedia] Failed to read original of \(document.id)")
            return nil
        }
        let source = document.crop.flatMap { canvas.cropping(to: $0) } ?? canvas
        return try? ScreenshotImageExport.encode(ScreenshotSnapshot(source: source, annotations: document.annotations), format: .png)
    }

    /// Renders the newest pending snapshot per item; older ones are skipped.
    private func schedulePreview(of document: ScreenshotMediaDocument, snapshot: ScreenshotSnapshot) {
        let id = document.id
        pendingPreviews[id] = (snapshot, document)
        guard previewWorkers.insert(id).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            while let next = pendingPreviews.removeValue(forKey: id), item(for: id) != nil {
                let written = await Task.detached(priority: .utility) {
                    self.writeRenderings(next.snapshot, of: next.document)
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
            self.schedulePreview(of: document, snapshot: snapshot)
        }
    }

    nonisolated private func writeRenderings(_ snapshot: ScreenshotSnapshot, of document: ScreenshotMediaDocument) -> Bool {
        do {
            if document.isEdited {
                try Self.write(snapshot, to: flattenedURL(for: document.id), documentDate: document.modifiedAt)
            } else {
                try? FileManager.default.removeItem(at: flattenedURL(for: document.id))
            }
            let thumbnail = try ScreenshotImageExport.composite(snapshot, maxDimension: Self.previewMaxDimension)
            try Self.write(ScreenshotSnapshot(source: thumbnail, annotations: []), to: previewURL(for: document.id),
                           documentDate: document.modifiedAt)
            return true
        } catch {
            AppLogError("[ScreenshotMedia] Failed to render \(document.id): \(error)")
            return false
        }
    }

    /// The file's modification date records the document it shows.
    nonisolated private static func write(_ snapshot: ScreenshotSnapshot, to url: URL, documentDate: Date) throws {
        try ScreenshotImageExport.write(snapshot, format: .png, to: url)
        try FileManager.default.setAttributes([.modificationDate: documentDate], ofItemAtPath: url.path)
    }

    nonisolated static func isFile(_ url: URL, currentFor document: ScreenshotMediaDocument) -> Bool {
        guard let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        return abs(date.timeIntervalSince(document.modifiedAt)) < 0.002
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
            var renderings = [folder.appendingPathComponent("thumbnail.png")]
            if document.isEdited { renderings.append(folder.appendingPathComponent("flattened.png")) }
            let stale = renderings.filter { !isFile($0, currentFor: document) }
            // A stale rendering may still show content a later mosaic covers.
            for url in stale { try? fileManager.removeItem(at: url) }
            return LoadedEntry(document: document, needsPreview: !stale.isEmpty)
        }
    }
}
