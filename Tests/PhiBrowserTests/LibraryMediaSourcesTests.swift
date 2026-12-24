// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import AVKit
import Combine
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class LibraryMediaSourcesTests: XCTestCase {
    private let suite = "MediaTests-" + UUID().uuidString
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var defaults: UserDefaults!
    private var folders: [LibraryMediaSource: URL] = [:]
    private var sources: LibraryMediaSources!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        for source in [LibraryMediaSource.downloads, .desktop, .documents] {
            let folder = root.appendingPathComponent(source.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            folders[source] = folder
        }
        sources = LibraryMediaSources(defaults: defaults, folders: folders)
    }

    override func tearDown() async throws {
        sources.disappear()
        sources = nil
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    @discardableResult
    private func write(_ name: String, in folder: LibraryMediaSource, screenshot: Bool = false) throws -> URL {
        let url = try XCTUnwrap(folders[folder]).appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url, options: .atomic)
        if screenshot { try tag(url) }
        return url
    }

    private func tag(_ url: URL) throws {
        let flag = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
        let code = flag.withUnsafeBytes {
            setxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, $0.count, 0, 0)
        }
        XCTAssertEqual(code, 0)
    }

    private var visible: Set<String> { Set(sources.files.map { $0.url.lastPathComponent }) }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    func testMoviePreviewPlaysOncePreservesPauseAndStopsOnDismissal() async throws {
        let store = ScreenshotMediaStore(root: root.appendingPathComponent("captures"), sources: sources)
        let clip = try XCTUnwrap(Bundle.main.url(forResource: "login-dot-bg", withExtension: "mp4"))
        let folder = try XCTUnwrap(folders[.downloads])
        try FileManager.default.copyItem(at: clip, to: folder.appendingPathComponent("clip.mp4"))
        sources.setEnabled(true, for: .downloads)
        sources.appear()
        try await waitFor { self.sources.files.count == 1 }
        let movie = try XCTUnwrap(sources.files.first)
        func preview(topInset: CGFloat) -> LibraryMediaPreview {
            LibraryMediaPreview(store: store, items: [.file(movie)], id: movie.id, topInset: topInset, inset: 16,
                                close: {}, step: { _ in }, edit: { _ in }, openPage: { _ in })
        }
        let host = NSHostingView(rootView: preview(topInset: 0))
        host.sizingOptions = []
        let window = NSPanel(contentRect: NSRect(x: 20, y: 20, width: 740, height: 460),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        try await waitFor { self.find(AVPlayerView.self, in: host)?.player != nil }
        let view = try XCTUnwrap(find(AVPlayerView.self, in: host))
        XCTAssertNotEqual(view.controlsStyle, .none)
        let player = try XCTUnwrap(view.player)
        try await waitFor { player.currentTime().seconds > 0.1 }
        player.pause()
        let initialHeight = view.bounds.height
        host.rootView = preview(topInset: 32)
        try await waitFor { view.bounds.height < initialHeight }
        XCTAssertTrue(find(AVPlayerView.self, in: host)?.player === player)
        XCTAssertEqual(player.rate, 0)
        player.play()
        try await waitFor { player.rate > 0 }
        window.contentView = nil
        try await waitFor { player.rate == 0 && player.currentItem == nil }
    }

    func testMediaViewMountsWithoutCapturesAndReleasesListenersWhenDetached() async throws {
        let store = ScreenshotMediaStore(root: root.appendingPathComponent("captures"), sources: sources)
        let image = try XCTUnwrap(ScreenshotSceneRenderer.bitmapContext(width: 160, height: 120)?.makeImage())
        let data = try ScreenshotImageExport.encode(ScreenshotSnapshot(source: image, annotations: []), format: .png)
        try data.write(to: folders[.downloads]!.appendingPathComponent("garden.png"))
        let view = LibraryMediaView(store: store, query: .constant(""), isPreviewing: false, compact: false,
                                    open: { _ in }, openPage: { _ in }, preview: { _ in })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 740, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderBack(nil)
        try await waitFor { store.isLoaded }
        host.layoutSubtreeIfNeeded()
        let search = try XCTUnwrap(find(NSSearchField.self, in: host))
        XCTAssertTrue(search.isEnabled)
        XCTAssertGreaterThan(search.bounds.width, 100)
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
        sources.setEnabled(true, for: .downloads)
        try await waitFor { self.visible == ["garden.png"] }
        XCTAssertEqual(sources.monitoredFolders, [folders[.downloads]!])
        window.contentView = nil
        try await waitFor { self.sources.monitoredFolders.isEmpty }
    }

    func testScreenshotsAloneReadAllThreeRootsAndUnionDoesNotDuplicate() async throws {
        try write("download.png", in: .downloads, screenshot: true)
        try write("desktop.heic", in: .desktop, screenshot: true)
        try write("documents.jpg", in: .documents, screenshot: true)
        try write("Screenshot 1.png", in: .downloads)
        try write("photo.png", in: .desktop)
        try write("movie.mov", in: .downloads)
        try write("other.txt", in: .downloads)
        try write(".hidden.png", in: .downloads, screenshot: true)
        let nested = folders[.downloads]!.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try write("nested/nested.png", in: .downloads, screenshot: true)
        try FileManager.default.createSymbolicLink(at: folders[.downloads]!.appendingPathComponent("link.png"),
                                                   withDestinationURL: nested.appendingPathComponent("nested.png"))

        sources.appear()
        XCTAssertEqual(sources.enabled, [.phiCaptures])
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
        sources.setEnabled(true, for: .screenshots)
        try await waitFor { !self.sources.isLoading }
        XCTAssertEqual(sources.monitoredFolders, Set(folders.values))
        XCTAssertEqual(visible, ["download.png", "desktop.heic", "documents.jpg"])

        let screenshotID = try XCTUnwrap(sources.files.first { $0.url.lastPathComponent == "download.png" }?.id)
        sources.setEnabled(true, for: .downloads)
        XCTAssertTrue(sources.files.contains { $0.id == screenshotID })
        try await waitFor { !self.sources.isLoading }
        XCTAssertTrue(sources.files.contains { $0.id == screenshotID })
        XCTAssertEqual(visible, ["download.png", "desktop.heic", "documents.jpg", "Screenshot 1.png", "movie.mov"])
        XCTAssertEqual(sources.files.count, 5)
        XCTAssertEqual(sources.files.filter(\.isMovie).count, 1)
        sources.setEnabled(false, for: .downloads)
        XCTAssertTrue(sources.files.contains { $0.id == screenshotID })
        try await waitFor { !self.sources.isLoading }
        XCTAssertTrue(sources.files.contains { $0.id == screenshotID })
        XCTAssertEqual(visible, ["download.png", "desktop.heic", "documents.jpg"])
        XCTAssertEqual(sources.monitoredFolders.count, 3)
        sources.setEnabled(false, for: .screenshots)
        XCTAssertTrue(sources.files.isEmpty)
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
    }

    func testSetupStartsWithFoldersOffAndStaysClosedOnceSourcesAreChosen() {
        XCTAssertTrue(sources.needsSetup)
        XCTAssertEqual(sources.enabled, [.phiCaptures])
        sources.setEnabled(true, for: .desktop)
        XCTAssertTrue(sources.needsSetup)
        let relaunched = LibraryMediaSources(defaults: defaults, folders: folders)
        XCTAssertFalse(relaunched.needsSetup)
        XCTAssertEqual(relaunched.enabled, [.phiCaptures, .desktop])
    }

    func testFinishingSetupWithoutChoosingKeepsFoldersOff() {
        sources.finishSetup()
        XCTAssertFalse(sources.needsSetup)
        let relaunched = LibraryMediaSources(defaults: defaults, folders: folders)
        XCTAssertFalse(relaunched.needsSetup)
        XCTAssertEqual(relaunched.enabled, [.phiCaptures])
    }

    func testPanesShareOneRefreshSubscriptionOnlyWhileFoldersAreNeeded() async throws {
        let notifications = PassthroughSubject<Notification, Never>()
        var subscriptions = 0
        var cancellations = 0
        let events = notifications.handleEvents(
            receiveSubscription: { _ in subscriptions += 1 },
            receiveCancel: { cancellations += 1 }
        )
        sources = LibraryMediaSources(defaults: defaults, folders: folders, refreshEvents: events.eraseToAnyPublisher())
        sources.appear()
        XCTAssertEqual(subscriptions, 0)
        let folder = try XCTUnwrap(folders[.downloads])
        try FileManager.default.removeItem(at: folder)
        sources.setEnabled(true, for: .downloads)
        try await waitFor { self.sources.unavailable == [.downloads] }
        sources.appear()
        XCTAssertEqual(subscriptions, 1)
        sources.disappear()
        XCTAssertEqual(cancellations, 0)

        // No directory descriptor exists yet, so only the shared event can recover this root.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("recovered.png", in: .downloads)
        notifications.send(Notification(name: NSApplication.didBecomeActiveNotification))
        try await waitFor { self.visible == ["recovered.png"] }
        sources.setEnabled(true, for: .screenshots)
        sources.setEnabled(false, for: .downloads)
        XCTAssertEqual(subscriptions, 1)
        XCTAssertEqual(cancellations, 0)
        sources.setEnabled(false, for: .screenshots)
        XCTAssertEqual(cancellations, 1)
        sources.setEnabled(true, for: .desktop)
        XCTAssertEqual(subscriptions, 2)
        sources.disappear()
        XCTAssertEqual(cancellations, 2)
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
    }

    func testStopsUnusedWatchesAndSharesRemainingOnesAcrossPanes() async throws {
        try write("file.png", in: .downloads, screenshot: true)
        try write("other.jpeg", in: .desktop)
        sources.setEnabled(true, for: .screenshots)
        sources.setEnabled(true, for: .downloads)
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
        sources.appear()
        sources.appear()
        try await waitFor { self.sources.monitoredFolders.count == 3 && !self.sources.isLoading }
        sources.setEnabled(false, for: .screenshots)
        XCTAssertEqual(sources.monitoredFolders, [folders[.downloads]!])
        XCTAssertEqual(visible, ["file.png"])
        sources.disappear()
        XCTAssertEqual(sources.monitoredFolders.count, 1)
        sources.disappear()
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
        XCTAssertTrue(sources.files.isEmpty)
        let reloaded = LibraryMediaSources(defaults: defaults, folders: folders)
        XCTAssertEqual(reloaded.enabled, [.downloads, .phiCaptures])
        reloaded.setEnabled(false, for: .downloads)
        reloaded.setEnabled(false, for: .phiCaptures)
        XCTAssertTrue(LibraryMediaSources(defaults: defaults, folders: folders).enabled.isEmpty)
    }

    func testLateScreenshotTagAndRemovalArriveWithoutManualRefresh() async throws {
        sources.setEnabled(true, for: .screenshots)
        sources.appear()
        try await waitFor { !self.sources.isLoading }
        let url = try write("late.png", in: .documents)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(sources.files.isEmpty)
        try tag(url)
        try await waitFor { self.visible == ["late.png"] }
        try FileManager.default.removeItem(at: url)
        try await waitFor { self.sources.files.isEmpty }
    }

    func testDisabledFolderCannotRepublishPendingResults() async throws {
        sources.appear()
        sources.setEnabled(true, for: .desktop)
        try await waitFor { !self.sources.isLoading }
        try write("just-added.png", in: .desktop)
        sources.setEnabled(false, for: .desktop)
        sources.setEnabled(true, for: .documents)
        sources.setEnabled(false, for: .documents)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(sources.monitoredFolders.isEmpty)
        XCTAssertTrue(sources.files.isEmpty)
        XCTAssertFalse(sources.isLoading)
    }

    func testMergedSearchAndNavigationRespectSourceSelection() async throws {
        let store = ScreenshotMediaStore(root: root.appendingPathComponent("captures"), sources: sources)
        let id = try XCTUnwrap(store.add(pngData: Data([1]), sourceURL: "https://example.test", title: "My Page",
                                         captureKind: .fullPage, date: .distantPast))
        try write("my photo.png", in: .downloads)
        sources.setEnabled(true, for: .downloads)
        sources.appear()
        try await waitFor { self.sources.files.count == 1 }
        let file = try XCTUnwrap(sources.files.first)
        let results = store.libraryItems(matching: " MY ")
        XCTAssertEqual(results.map(\.id), [file.id, id])
        XCTAssertEqual(store.libraryItems(matching: "photo").map(\.id), [file.id])
        let navigation = LibraryViewModule.NavigationState()
        navigation.mediaPreview = file.id
        navigation.stepMediaPreview(by: 1, in: results)
        XCTAssertEqual(navigation.mediaPreview, id)
        sources.setEnabled(false, for: .phiCaptures)
        XCTAssertEqual(store.libraryItems(matching: "").map(\.id), [file.id])
        XCTAssertNotNil(store.item(for: id))
        sources.setEnabled(false, for: .downloads)
        XCTAssertTrue(store.libraryItems(matching: "").isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
    }

    func testMissingFolderCanRecoverAndRebind() async throws {
        let folder = try XCTUnwrap(folders[.documents])
        try FileManager.default.removeItem(at: folder)
        sources.setEnabled(true, for: .documents)
        sources.appear()
        try await waitFor { self.sources.unavailable == [.documents] }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("recovered.jpg", in: .documents)
        sources.refresh()
        try await waitFor { self.visible == ["recovered.jpg"] }
        XCTAssertEqual(sources.monitoredFolders, [folder])
        XCTAssertTrue(sources.unavailable.isEmpty)
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved"))
        try await waitFor { self.sources.monitoredFolders.isEmpty && self.sources.files.isEmpty }
    }
}
