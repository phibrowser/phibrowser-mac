import AppKit
import SwiftUI

@main struct NativeHistoryHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = HarnessDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
@MainActor final class HarnessDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    let model: NativeHistoryModel = {
        let model = NativeHistoryModel()
        model.grouped = false
        return model
    }()
    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1140, height: 820), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Phi Native History · Isolated Demo"
        window.minSize = NSSize(width: 840, height: 560)
        window.contentView = NSHostingView(rootView: NativeHistoryView(model: model).background(Color(nsColor: .textBackgroundColor)))
        window.center(); window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        if let index = CommandLine.arguments.firstIndex(of: "--screenshots"), CommandLine.arguments.indices.contains(index + 1) {
            let path = CommandLine.arguments[index + 1]
            Task { await captureScenarios(path: path); NSApp.terminate(nil) }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func captureScenarios(path: String) async {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try await Task.sleep(for: .seconds(1))
            try capture(path + "/01-history.png")
            model.filter.keyword = "cache"; model.filter.host = "example.com"
            try await Task.sleep(for: .seconds(1))
            try capture(path + "/02-filter.png")
            if let visit = model.visits.dropFirst(3).first { await model.showContext(visit) }
            let contextPanel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
            contextPanel.contentView = NSHostingView(rootView: HistoryContextView(model: model) { _ in })
            contextPanel.orderFront(nil)
            try await Task.sleep(for: .milliseconds(300))
            try capture(path + "/03-context.png", view: contextPanel.contentView)
            contextPanel.orderOut(nil)
            model.closeContext(); model.setTab(.archives)
            try await Task.sleep(for: .seconds(1))
            try capture(path + "/04-archives.png")
            model.setTab(.visits)
            try await Task.sleep(for: .seconds(1))
            model.filter = HistoryFilter(range: .today)
            try await Task.sleep(for: .seconds(1))
            try capture(path + "/07-today.png")
            model.filter = HistoryFilter(range: .yesterday)
            try await Task.sleep(for: .seconds(1))
            try capture(path + "/09-yesterday.png")
            var earlier = HistoryFilter(range: .custom)
            earlier.start = Calendar.current.date(byAdding: .day, value: -4, to: Calendar.current.startOfDay(for: Date())) ?? Date()
            earlier.end = earlier.start
            model.filter = earlier
            try await Task.sleep(for: .seconds(1))
            try capture(path + "/10-earlier-day.png")
            model.filter = HistoryFilter(range: .today)
            try await Task.sleep(for: .seconds(1))
            model.startSelecting(model.visits.first?.id)
            try await Task.sleep(for: .seconds(1))
            if let second = model.loadedIDs.dropFirst().first { model.toggle(second) }
            try capture(path + "/06-selection.png")
            model.selecting = false; model.clearSelection(); model.setTab(.archives)
            let calendar = Calendar.current
            let year = calendar.component(.year, from: Date())
            model.filter.range = .custom
            model.filter.start = calendar.date(from: DateComponents(year: year - 1, month: 12, day: 29)) ?? Date()
            model.filter.end = calendar.date(from: DateComponents(year: year, month: 1, day: 3)) ?? Date()
            model.showCalendar = true
            try await Task.sleep(for: .seconds(1))
            guard let popup = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.contentView != nil && $0.frame.width > 500 }) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try capture(path + "/05-calendar-range.png", view: popup.contentView)
            model.showCalendar = false
            try await Task.sleep(for: .milliseconds(500))
            model.filter = HistoryFilter(range: .today)
            model.showCalendar = true
            try await Task.sleep(for: .seconds(1))
            guard let singlePopup = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.contentView != nil && $0.frame.width > 250 }) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try capture(path + "/08-calendar-single.png", view: singlePopup.contentView)
            model.showCalendar = false
            print("Screenshots saved to \(path)")
        } catch { print("Screenshot failure: \(error)") }
    }
    func capture(_ path: String, view: NSView? = nil) throws {
        guard let view = view ?? window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: URL(fileURLWithPath: path))
    }
}
