// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The last choice per input in the V2 omnibox and how often each command ran
/// from it, one file per account and profile. It lives outside SwiftData and
/// the omnibox FIFO, so a write never makes displayed results stale, and it is
/// never synced.
@MainActor
final class OmniboxLearningStore {
    struct Limits {
        var maxEntries = 2000
        var maxTextBytes = 256
        var window: TimeInterval = 90 * 24 * 60 * 60
        var maxSnapshotBytes = 256 * 1024
        var saveDelay: Duration = .seconds(1)
    }

    private struct File: Codable {
        static let currentVersion = 2
        var version = currentVersion
        var entries: [OmniboxNativeLearningEntry]
        /// By command ID. Absent in files written before commands were counted.
        var commandUsage: [String: OmniboxCommandUsage]?
    }

    /// Posted with the store as its object after a choice or a command run is
    /// recorded or removed.
    static let didChangeNotification = Notification.Name("OmniboxLearningStoreDidChange")

    private static var stores: [URL: OmniboxLearningStore] = [:]
    private static let ioQueue = DispatchQueue(label: "com.phibrowser.omnibox-learning", qos: .utility)

    /// One cache per file, shared by every window of the profile.
    static func store(directory: URL, profileID: String) -> OmniboxLearningStore {
        let name = profileID.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        let url = directory.appendingPathComponent("OmniboxLearning-\(name).json")
        if let store = stores[url] { return store }
        let store = OmniboxLearningStore(fileURL: url)
        stores[url] = store
        return store
    }

    let fileURL: URL
    private let limits: Limits
    private(set) var entries: [OmniboxNativeLearningEntry]
    private var commandUsage: [String: OmniboxCommandUsage]
    private var saveTask: Task<Void, Never>?

    init(fileURL: URL, limits: Limits = Limits(), now: Date = Date()) {
        self.fileURL = fileURL
        self.limits = limits
        let file = Self.load(fileURL)
        let cutoff = now.timeIntervalSince1970 - limits.window
        entries = (file?.entries ?? []).filter { $0.lastUsed >= cutoff }
        commandUsage = (file?.commandUsage ?? [:]).filter { $0.value.lastUsed >= cutoff }
    }

    /// Replaces the previous choice for `text`. A nil `entityID` records an
    /// ordinary row.
    func record(text: String, kind: OmniboxNativeEntityKind?, entityID: String?, now: Date = Date()) {
        guard (kind == nil) == (entityID == nil), entityID?.isEmpty != true else { return }
        record(.init(text: text, kind: kind, entityID: entityID, lastUsed: now.timeIntervalSince1970))
    }

    /// Replaces the previous choice for `text` with a command.
    func record(text: String, commandID: String, now: Date = Date()) {
        guard !commandID.isEmpty else { return }
        record(.init(text: text, kind: nil, entityID: nil, commandID: commandID,
                     lastUsed: now.timeIntervalSince1970))
    }

    private func record(_ entry: OmniboxNativeLearningEntry) {
        guard !entry.text.isEmpty, entry.text.utf8.count <= limits.maxTextBytes else { return }
        entries.removeAll { $0.text == entry.text }
        entries.append(entry)
        if entries.count > limits.maxEntries {
            entries.sort { $0.lastUsed > $1.lastUsed }
            entries.removeLast(entries.count - limits.maxEntries)
        }
        didChange()
    }

    /// Counts one run of a command from the omnibox. A command not run for
    /// the decay window starts again from zero.
    func recordCommandUse(_ commandID: String, now: Date = Date()) {
        guard !commandID.isEmpty else { return }
        let time = now.timeIntervalSince1970
        let previous = commandUsage[commandID].flatMap { $0.lastUsed >= time - limits.window ? $0.count : nil } ?? 0
        commandUsage[commandID] = .init(count: previous + 1, lastUsed: time)
        didChange()
    }

    func commandUseCount(_ commandID: String, now: Date = Date()) -> Int {
        guard let usage = commandUsage[commandID],
              usage.lastUsed >= now.timeIntervalSince1970 - limits.window else { return 0 }
        return usage.count
    }

    /// Ordinary choices and choices of the given `kind:entityID` and
    /// `command:commandID` keys inside the decay window, most recent first,
    /// within the snapshot byte budget.
    func snapshotEntries(for keys: Set<String>, now: Date = Date()) -> [OmniboxNativeLearningEntry] {
        let cutoff = now.timeIntervalSince1970 - limits.window
        let encoder = JSONEncoder()
        var bytes = 2
        var result: [OmniboxNativeLearningEntry] = []
        for entry in entries.sorted(by: { $0.lastUsed > $1.lastUsed })
        where entry.lastUsed >= cutoff && entry.isIncluded(in: keys) {
            guard let size = try? encoder.encode(entry).count else { continue }
            bytes += size + 1
            guard bytes <= limits.maxSnapshotBytes else { break }
            result.append(entry)
        }
        return result
    }

    /// History in [begin, end) was deleted; inputs last used there go with it.
    func removeEntries(lastUsedFrom begin: Double, to end: Double) {
        let count = entries.count
        entries.removeAll { $0.lastUsed >= begin && $0.lastUsed < end }
        guard entries.count != count else { return }
        AppLogInfo("[OmniboxLearning] removed \(count - entries.count) entries after history deletion")
        didChange()
    }

    private func didChange() {
        scheduleSave()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let delay = limits.saveDelay
        saveTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.save()
        }
    }

    private func save() {
        saveTask = nil
        let file = File(entries: entries, commandUsage: commandUsage.isEmpty ? nil : commandUsage)
        guard let data = try? JSONEncoder().encode(file) else { return }
        let url = fileURL
        Self.ioQueue.async {
            // No intermediate directories: a removed account directory stays removed.
            do { try data.write(to: url, options: .atomic) } catch {
                AppLogWarn("[OmniboxLearning] save failed: \(error.localizedDescription)")
            }
        }
    }

    private static func load(_ url: URL) -> File? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            let file = try JSONDecoder().decode(File.self, from: data)
            return file.version == File.currentVersion ? file : nil
        } catch {
            AppLogWarn("[OmniboxLearning] unreadable file moved aside: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: url.appendingPathExtension("corrupt"))
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("corrupt"))
            return nil
        }
    }
}

private extension OmniboxNativeLearningEntry {
    func isIncluded(in keys: Set<String>) -> Bool {
        if let commandID { return keys.contains("command:\(commandID)") }
        guard let kind, let entityID else { return true }
        return keys.contains("\(kind.rawValue):\(entityID)")
    }
}
