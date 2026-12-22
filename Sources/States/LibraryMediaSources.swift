// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import Combine
import Observation
import UniformTypeIdentifiers

enum LibraryMediaSource: String, CaseIterable {
    case phiCaptures, screenshots, downloads, desktop, documents
}

/// A reference to a file owned by the user. Only Phi captures have an editable document.
struct LocalMediaFile: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let date: Date
    let isMovie: Bool
    let version: Version

    struct Version: Hashable {
        let identifier: AnyHashable?
        let modified: Date?
        let attributesModified: Date?
        let size: Int?
        let isDownloaded: Bool
    }
}

enum LibraryMediaItem: Identifiable {
    case capture(ScreenshotMediaStore.Item)
    case file(LocalMediaFile)

    var id: UUID {
        switch self {
        case .capture(let item): item.id
        case .file(let file): file.id
        }
    }
}

/// All visible Media panes share the store's sources. A folder can supply both
/// regular media and system screenshots, but it needs only one directory descriptor.
@MainActor @Observable
final class LibraryMediaSources {
    typealias Source = LibraryMediaSource
    private static let defaultsKey = "library.media.sources"
    private let defaults: UserDefaults
    private let folders: [Source: URL]
    private let refreshEvents: AnyPublisher<Notification, Never>
    private(set) var enabled: Set<Source>
    /// Offers the folder sources in Media until the user has chosen sources once.
    private(set) var needsSetup: Bool
    private(set) var files: [LocalMediaFile] = []
    private(set) var unavailable: Set<Source> = []
    private(set) var isLoading = false
    @ObservationIgnored private var readers = 0
    @ObservationIgnored private var watches: [URL: MediaFolderWatch] = [:]
    @ObservationIgnored private var refreshSubscription: AnyCancellable?

    init(defaults: UserDefaults = .standard, folders: [Source: URL] = [
        .downloads: .downloadsDirectory, .desktop: .desktopDirectory, .documents: .documentsDirectory
    ], refreshEvents: AnyPublisher<Notification, Never> = NotificationCenter.default
        .publisher(for: NSApplication.didBecomeActiveNotification)
        .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
        .eraseToAnyPublisher()) {
        self.defaults = defaults
        self.folders = folders
        self.refreshEvents = refreshEvents
        enabled = defaults.stringArray(forKey: Self.defaultsKey)
            .map { Set($0.compactMap(Source.init(rawValue:))) } ?? [.phiCaptures]
        needsSetup = defaults.object(forKey: Self.defaultsKey) == nil
    }

    func setEnabled(_ value: Bool, for source: Source) {
        guard value != enabled.contains(source) else { return }
        if value { enabled.insert(source) } else { enabled.remove(source) }
        save()
        if source != .phiCaptures { updateWatches() }
    }

    func finishSetup() {
        needsSetup = false
        save()
    }

    private func save() {
        defaults.set(enabled.map(\.rawValue).sorted(), forKey: Self.defaultsKey)
    }

    func appear() {
        readers += 1
        if readers == 1 { updateWatches() }
    }

    func disappear() {
        guard readers > 0 else { return }
        readers -= 1
        if readers == 0 { updateWatches() }
    }

    func refresh() {
        for watch in watches.values { watch.requestScan() }
    }

    var monitoredFolders: Set<URL> {
        Set(watches.values.filter { $0.source != nil }.map(\.folder))
    }

    private func updateWatches() {
        var screenshotsOnlyByFolder: [URL: Bool] = [:]
        if readers > 0 {
            if enabled.contains(.screenshots) {
                for folder in folders.values { screenshotsOnlyByFolder[folder] = true }
            }
            for (source, folder) in folders where enabled.contains(source) {
                screenshotsOnlyByFolder[folder] = false
            }
        }
        for (folder, watch) in watches where screenshotsOnlyByFolder[folder] == nil {
            watch.stop()
            watches[folder] = nil
        }
        for (folder, screenshotsOnly) in screenshotsOnlyByFolder {
            if let watch = watches[folder] {
                watch.setScreenshotsOnly(screenshotsOnly)
                continue
            }
            let watch = MediaFolderWatch(folder: folder, screenshotsOnly: screenshotsOnly) { [weak self] in
                self?.publish()
            }
            watches[folder] = watch
            watch.requestScan()
        }
        if watches.isEmpty {
            refreshSubscription = nil
        } else if refreshSubscription == nil {
            refreshSubscription = refreshEvents
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refresh() }
        }
        publish()
    }

    private func publish() {
        isLoading = watches.values.contains { !$0.loaded }
        unavailable = Set(folders.compactMap { watches[$0.value]?.failed == true ? $0.key : nil })
        let sorted = watches.values.flatMap(\.files).sorted {
            $0.date == $1.date ? $0.url.path < $1.url.path : $0.date > $1.date
        }
        if sorted != files { files = sorted }
    }
}

extension ScreenshotMediaStore {
    func libraryItems(matching query: String) -> [LibraryMediaItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let captures = sources.enabled.contains(.phiCaptures) ? items(matching: term) : []
        let files = sources.files
        if files.isEmpty { return captures.map(LibraryMediaItem.capture) }
        // Both inputs are already newest first. Keep keyboard navigation in exactly the grid order.
        var result: [LibraryMediaItem] = []
        var pending = captures[...]
        for file in files where term.isEmpty || file.url.lastPathComponent.localizedStandardContains(term) {
            while let first = pending.first, first.document.createdAt >= file.date {
                result.append(.capture(pending.removeFirst()))
            }
            result.append(.file(file))
        }
        result.append(contentsOf: pending.map(LibraryMediaItem.capture))
        return result
    }
}

@MainActor
private final class MediaFolderWatch {
    let folder: URL
    private var screenshotsOnly: Bool
    private let changed: () -> Void
    private(set) var source: DispatchSourceFileSystemObject?
    private(set) var loaded = false
    private(set) var failed = false
    private(set) var files: [LocalMediaFile] = []
    private var snapshot: [URL: Candidate] = [:]
    private var scan: Task<Void, Never>?
    private var pending = false
    private var retry: Task<Void, Never>?

    init(folder: URL, screenshotsOnly: Bool, changed: @escaping () -> Void) {
        self.folder = folder
        self.screenshotsOnly = screenshotsOnly
        self.changed = changed
    }

    deinit { source?.cancel() }

    func setScreenshotsOnly(_ value: Bool) {
        guard value != screenshotsOnly else { return }
        cancelScan()
        screenshotsOnly = value
        // Keep the descriptor and file IDs. Publish the new filter in one update
        // so other windows never lose a preview that still matches.
        loaded = false
        requestScan()
    }

    func stop() {
        source?.cancel()
        source = nil
        cancelScan()
    }

    private func cancelScan() {
        scan?.cancel()
        scan = nil
        pending = false
        retry?.cancel()
        retry = nil
    }

    /// A burst of writes schedules at most one follow-up pass. Start watching before
    /// enumerating so a file added during the initial scan cannot fall through a gap.
    func requestScan(debounce: Bool = false, retryOnly: Bool = false) {
        guard scan == nil else {
            pending = true
            return
        }
        retry?.cancel()
        scan = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled, let self else { return }
            pending = false
            if source == nil {
                let fd = await Task.detached(priority: .utility) { [folder] in
                    Darwin.open(folder.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
                }.value
                guard !Task.isCancelled else {
                    if fd >= 0 { Darwin.close(fd) }
                    return
                }
                if fd >= 0 { installSource(fd) }
            }
            let work = Task.detached(priority: .utility) { [folder, screenshotsOnly, snapshot, loaded] in
                let entries = try Self.read(folder, screenshotsOnly: screenshotsOnly, previous: snapshot,
                                            initial: !loaded, retryOnly: retryOnly)
                let next = entries.values.compactMap(\.retryAt).min()
                let visible = loaded && entries == snapshot ? nil : entries.values.compactMap { $0.visible ? $0.file : nil }
                return (entries: entries, nextRetry: next, visible: visible)
            }
            let result = await withTaskCancellationHandler {
                try? await work.value
            } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            scan = nil
            let unavailable = result == nil || source == nil
            let needsUpdate = !loaded || failed != unavailable || result?.visible != nil || result == nil
            loaded = true
            failed = unavailable
            if result == nil {
                source?.cancel()
                source = nil
                files = []
            }
            snapshot = result?.entries ?? [:]
            if let updated = result?.visible { files = updated }
            if needsUpdate { changed() }
            if pending {
                requestScan(debounce: true)
            } else if let next = result?.nextRetry {
                retry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) }
                    catch { return }
                    self?.requestScan(retryOnly: true)
                }
            }
        }
    }

    private func installSource(_ fd: Int32) {
        let events: DispatchSource.FileSystemEvent = [.write, .rename, .delete, .revoke]
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
        watcher.setCancelHandler { Darwin.close(fd) }
        watcher.setEventHandler { [weak self] in
            guard let self, let source = self.source else { return }
            if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                // Reopen the configured path, never follow a moved directory.
                self.stop()
                self.snapshot = [:]
                self.files = []
                self.changed()
            }
            self.requestScan(debounce: true)
        }
        source = watcher
        watcher.resume()
    }

    private struct Candidate: Equatable {
        let file: LocalMediaFile
        let visible: Bool
        let attempts: Int
        let retryAt: Date?
    }

    private nonisolated static func read(_ folder: URL, screenshotsOnly: Bool,
                                        previous: [URL: Candidate], initial: Bool, retryOnly: Bool) throws -> [URL: Candidate] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileResourceIdentifierKey,
            .addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey, .attributeModificationDateKey,
            .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        let now = Date()
        let urls: [URL]
        var result = retryOnly ? previous : [:]
        if retryOnly {
            // Re-read only pending files, without reusing the enumeration's cached URL values.
            urls = previous.compactMap { url, candidate in
                guard let deadline = candidate.retryAt, deadline <= now else { return nil }
                result[url] = nil
                return URL(fileURLWithPath: url.path)
            }
        } else {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                               options: .skipsHiddenFiles)
        }
        var types: [String: UTType] = [:]
        for url in urls {
            try Task.checkCancellation()
            let ext = url.pathExtension.lowercased()
            guard !ext.isEmpty, let type = types[ext] ?? UTType(filenameExtension: ext) else { continue }
            types[ext] = type
            let movie = type.conforms(to: .movie)
            guard ((!screenshotsOnly && movie) || type.conforms(to: .image)),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let local = values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus != .notDownloaded
            let version = LocalMediaFile.Version(identifier: values.fileResourceIdentifier as? AnyHashable,
                                                 modified: values.contentModificationDate,
                                                 attributesModified: values.attributeModificationDate,
                                                 size: values.fileSize, isDownloaded: local)
            let old = previous[url]
            if !initial, let old, old.file.version == version, (old.retryAt ?? .distantFuture) > now {
                result[url] = old
                continue
            }
            let date = values.addedToDirectoryDate ?? values.creationDate ?? values.contentModificationDate ?? .distantPast
            let file = LocalMediaFile(id: old?.file.id ?? UUID(), url: url, date: date, isMovie: movie, version: version)
            let visible = (!local || values.fileSize != 0) && (!screenshotsOnly || isScreenshot(url))
            // A writer may add the screenshot attribute after the directory event. Only
            // retry fresh arrivals, not every ordinary photo already on the desktop.
            let attempts = !initial && old?.file.version.identifier == version.identifier ? (old?.attempts ?? 0) : 0
            let retry = !visible && attempts < 2 && (!initial || date > now.addingTimeInterval(-4))
            result[url] = Candidate(file: file, visible: visible, attempts: attempts + 1,
                                    retryAt: retry ? now.addingTimeInterval(attempts == 0 ? 1 : 2) : nil)
        }
        return result
    }

    private nonisolated static func isScreenshot(_ url: URL) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        guard count > 0,
              let value = try? PropertyListSerialization.propertyList(from: Data(bytes.prefix(count)), format: nil)
                as? Bool else { return false }
        return value
    }
}
