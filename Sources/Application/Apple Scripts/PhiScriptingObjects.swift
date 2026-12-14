// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// The rules behind the Chrome-compatible scripting objects (`window`, `tab`
/// in Phi.sdef) that do not need a live app.
enum PhiScriptingObjectRules {
    /// What a window showing anything but a normal user Space is called: the
    /// shell carries its active tab's title, which may be an incognito page's.
    static let neutralWindowName = "Phi"
    static let applicationWindowsKey = "scriptingWindows"
    static let windowTabsKey = "tabs"

    enum WindowMode: String {
        case normal
        case incognito
    }

    static func windowMode(displayedSpaceId: String?) -> WindowMode {
        guard let displayedSpaceId,
              SpaceManager.isIncognitoSpaceId(displayedSpaceId) else {
            return .normal
        }
        return .incognito
    }

    /// The shell title follows the presented session, which lags the
    /// published active Space while a switch builds its target session, so a
    /// switch away from an Incognito Space would otherwise expose its title.
    static func windowName(
        title: String,
        activeSpaceId: String?,
        presentedSpaceId: String?,
        userSpaceIds: Set<String>
    ) -> String {
        guard let activeSpaceId,
              presentedSpaceId == activeSpaceId,
              userSpaceIds.contains(activeSpaceId) else {
            return neutralWindowName
        }
        return title
    }

    @MainActor
    static var primaryScreenMaxY: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    /// `frame` in screen coordinates with the origin at the top left of the
    /// main display.
    static func topLeftOriginRect(_ frame: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(
            x: frame.minX,
            y: primaryScreenMaxY - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    /// A QuickDraw `Rect` (top, left, bottom, right), the value Cocoa scripting
    /// sends for `rectangle`; AppleScript reads it as {left, top, right, bottom}.
    static func quickDrawRectData(_ rect: CGRect) -> Data {
        let values = [rect.minY, rect.minX, rect.maxY, rect.maxX].map { value -> Int16 in
            Int16(min(max(value.rounded(), CGFloat(Int16.min)), CGFloat(Int16.max)))
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// 1-based, like every AppleScript index.
    static func activeTabIndex(tabIds: [Int], activeTabId: Int?) -> Int? {
        guard let activeTabId,
              let index = tabIds.firstIndex(of: activeTabId) else {
            return nil
        }
        return index + 1
    }

    /// Scripts may name an id as a number or as text (`window id "12"`, the
    /// way Chrome's text ids are written).
    static func integerUniqueID(_ value: Any) -> Int? {
        switch value {
        case let number as NSNumber:
            return Int(exactly: number.doubleValue)
        case let string as String:
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    /// Entries whose window is not in `orderedWindowNumbers` go last.
    static func frontToBack<Entry>(
        _ entries: [Entry],
        windowNumber: (Entry) -> Int,
        orderedWindowNumbers: [Int]
    ) -> [Entry] {
        let zOrder = Dictionary(
            orderedWindowNumbers.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return entries.sorted {
            (zOrder[windowNumber($0)] ?? .max) < (zOrder[windowNumber($1)] ?? .max)
        }
    }

    static let newTabURL = "chrome://newtab"

    /// Inverse of `topLeftOriginRect`.
    static func appKitFrame(fromTopLeftRect rect: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// The top-left-origin rect a script sets as `bounds`: QuickDraw `Rect`
    /// data (top, left, bottom, right), or a {left, top, right, bottom} list.
    static func topLeftRect(fromScriptBounds value: Any?) -> CGRect? {
        let top, left, bottom, right: CGFloat
        switch value {
        case let data as Data where data.count == 4 * MemoryLayout<Int16>.size:
            var edges = [Int16](repeating: 0, count: 4)
            _ = edges.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            (top, left, bottom, right) = (CGFloat(edges[0]), CGFloat(edges[1]), CGFloat(edges[2]), CGFloat(edges[3]))
        case let list as [Any] where list.count == 4:
            let edges = list.compactMap { ($0 as? NSNumber).map { CGFloat($0.doubleValue) } }
            guard edges.count == 4 else { return nil }
            (left, top, right, bottom) = (edges[0], edges[1], edges[2], edges[3])
        default:
            return nil
        }
        guard right > left, bottom > top else { return nil }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Grows `frame` to `minSize`, keeping its top-left corner in place.
    static func frame(_ frame: CGRect, grownTo minSize: CGSize) -> CGRect {
        let width = max(frame.width, minSize.width)
        let height = max(frame.height, minSize.height)
        return CGRect(x: frame.minX, y: frame.maxY - height, width: width, height: height)
    }

    static func boolValue(fromScriptValue value: Any?) -> Bool? {
        (value as? NSNumber)?.boolValue
    }

    /// The 0-based tab position for a 1-based script index.
    static func tabPosition(forScriptIndex index: Int, tabCount: Int) -> Int? {
        guard index >= 1, index <= tabCount else { return nil }
        return index - 1
    }

    /// Script text is read as the address bar reads it, as `open tab` does.
    static func navigationURL(forScriptValue value: Any?) -> Result<String, PhiScriptingObjectError> {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return .failure(.invalidURL)
        }
        guard !text.lowercased().hasPrefix("javascript:") else {
            return .failure(.javaScriptURL)
        }
        return .success(URLProcessor.processUserInput(text))
    }

    /// Nil when a new window may be made in the requested `mode`.
    static func windowModeError(forScriptValue value: Any?) -> PhiScriptingObjectError? {
        guard let value else { return nil }
        let mode = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch mode.flatMap(WindowMode.init(rawValue:)) {
        case .normal:
            return nil
        case .incognito:
            return .incognitoWindowUnsupported
        case nil:
            return .invalidMode
        }
    }

    /// The tab a `make` created: the focused one among those that were not
    /// there before, or the only new one.
    static func createdTabId(before: Set<Int>, after: [Int], focusedTabId: Int?) -> Int? {
        let newTabIds = after.filter { !before.contains($0) }
        if let focusedTabId, newTabIds.contains(focusedTabId) {
            return focusedTabId
        }
        return newTabIds.count == 1 ? newTabIds.first : nil
    }
}

/// Errors of the Chrome-compatible object model. The numbers Chrome also
/// raises keep Chrome's values; the rest are standard Apple event errors.
enum PhiScriptingObjectError: Error, Equatable {
    case noWindow
    case windowClosed
    case tabClosed
    case windowShowsPrivateSpace
    case invalidLocation
    case invalidURL
    case javaScriptURL
    case invalidMode
    case incognitoWindowUnsupported
    case invalidTabIndex
    case invalidBounds
    case invalidValue
    case fullScreen
    case unsupportedClass
    case operationFailed

    var number: Int {
        switch self {
        case .noWindow, .windowClosed, .tabClosed: -1728 // errAENoSuchObject
        case .windowShowsPrivateSpace: -10004 // errAEPrivilegeError
        case .invalidURL: 5
        case .javaScriptURL: 12
        case .invalidMode: 8
        case .invalidTabIndex: 9
        case .invalidBounds, .invalidValue: -1703 // errAEWrongDataType
        case .unsupportedClass: -10010 // errAECantHandleClass
        case .invalidLocation, .incognitoWindowUnsupported, .fullScreen, .operationFailed:
            -10000 // errAEEventFailed
        }
    }

    var message: String {
        switch self {
        case .noWindow: "Phi has no open browser windows."
        case .windowClosed: "The window is no longer open."
        case .tabClosed: "The tab is no longer open."
        case .windowShowsPrivateSpace: "The window shows an Incognito or agent Space, which scripts cannot change."
        case .invalidLocation: "A new tab can only be made in a window."
        case .invalidURL: "Invalid URL entered."
        case .javaScriptURL: "Phi does not run JavaScript from Apple Events."
        case .invalidMode: "Invalid mode entered."
        case .incognitoWindowUnsupported: "Phi cannot make incognito windows this way. Use create phi incognito window."
        case .invalidTabIndex: "Invalid tab index entered."
        case .invalidBounds: "Invalid bounds entered."
        case .invalidValue: "Invalid value entered."
        case .fullScreen: "The window is in full screen."
        case .unsupportedClass: "Phi can only make tabs and windows."
        case .operationFailed: "Phi could not complete the requested operation."
        }
    }

    func report(to command: NSScriptCommand? = NSScriptCommand.current()) {
        AppLogDebug("[PhiScripting] script error \(number): \(self)")
        command?.scriptErrorNumber = number
        command?.scriptErrorString = message
    }
}

/// One on-screen browser window (a `SpaceWindowSlot`'s shell), the scripting
/// `window` class. Its tabs are those of the Space it currently displays.
/// Instances are rebuilt for every access and only hold the slot weakly.
@MainActor
@objc(PhiScriptingWindow)
final class PhiScriptingWindow: NSObject {
    /// The shell window's number (`CGWindowID`), as `list windows` reports it.
    @objc let uniqueID: Int
    private weak var slot: SpaceWindowSlot?

    init(slot: SpaceWindowSlot, uniqueID: Int) {
        self.slot = slot
        self.uniqueID = uniqueID
        super.init()
    }

    static func liveWindows() -> [PhiScriptingWindow] {
        PhiScriptingDependencies.liveOrderedWindowSlots().map {
            PhiScriptingWindow(slot: $0.slot, uniqueID: $0.systemWindowId)
        }
    }

    static func liveWindow(withUniqueID uniqueID: Int) -> PhiScriptingWindow? {
        PhiScriptingDependencies.liveOrderedWindowSlots()
            .first { $0.systemWindowId == uniqueID }
            .map { PhiScriptingWindow(slot: $0.slot, uniqueID: $0.systemWindowId) }
    }

    nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let applicationDescription = NSScriptClassDescription(for: PhiApplication.self) else {
            return nil
        }
        return NSUniqueIDSpecifier(
            containerClassDescription: applicationDescription,
            containerSpecifier: nil,
            key: PhiScriptingObjectRules.applicationWindowsKey,
            uniqueID: NSNumber(value: uniqueID)
        )
    }

    private var nativeWindow: NSWindow? {
        slot?.shell?.window
    }

    private var showsUserSpace: Bool {
        guard let spaceId = slot?.activeSpaceId else { return false }
        return SpaceManager.shared.userSpaces.contains { $0.spaceId == spaceId }
    }

    /// The session of the displayed Space, when its tabs may be exposed.
    private var displayedSession: SpaceSessionWindowController? {
        guard showsUserSpace,
              let slot,
              let spaceId = slot.activeSpaceId,
              let controller = slot.windowController(for: spaceId),
              controller.browserType == .normal else {
            return nil
        }
        return controller
    }

    @objc var title: String {
        PhiScriptingObjectRules.windowName(
            title: nativeWindow?.title ?? "",
            activeSpaceId: slot?.activeSpaceId,
            presentedSpaceId: slot?.visibleController?.spaceId,
            userSpaceIds: Set(SpaceManager.shared.userSpaces.map(\.spaceId))
        )
    }

    @objc var orderedIndex: Int {
        let index = PhiScriptingDependencies.liveOrderedWindowSlots()
            .firstIndex { $0.systemWindowId == uniqueID }
        return index.map { $0 + 1 } ?? 0
    }

    @objc var boundsAsQDRect: Data? {
        guard let nativeWindow else { return nil }
        return PhiScriptingObjectRules.quickDrawRectData(
            PhiScriptingObjectRules.topLeftOriginRect(
                nativeWindow.frame,
                primaryScreenMaxY: PhiScriptingObjectRules.primaryScreenMaxY
            )
        )
    }

    @objc var hasCloseBox: Bool {
        nativeWindow?.styleMask.contains(.closable) ?? false
    }

    @objc var isMiniaturizable: Bool {
        nativeWindow?.isMiniaturizable ?? false
    }

    @objc var isMiniaturized: Bool {
        nativeWindow?.isMiniaturized ?? false
    }

    @objc var isResizable: Bool {
        nativeWindow?.isResizable ?? false
    }

    @objc var isVisible: Bool {
        nativeWindow?.isVisible ?? false
    }

    @objc var isZoomable: Bool {
        nativeWindow?.isZoomable ?? false
    }

    @objc var isZoomed: Bool {
        nativeWindow?.isZoomed ?? false
    }

    @objc var mode: String {
        PhiScriptingObjectRules.windowMode(displayedSpaceId: slot?.activeSpaceId).rawValue
    }

    @objc var tabs: [PhiScriptingTab] {
        guard let session = displayedSession else { return [] }
        return session.browserState.tabs.map { PhiScriptingTab(tab: $0, window: self) }
    }

    @objc(valueInTabsWithUniqueID:)
    func valueInTabs(withUniqueID uniqueID: Any) -> PhiScriptingTab? {
        guard let tabId = PhiScriptingObjectRules.integerUniqueID(uniqueID),
              let tab = displayedSession?.browserState.tabs.first(where: { $0.guid == tabId }) else {
            return nil
        }
        return PhiScriptingTab(tab: tab, window: self)
    }

    @objc var activeTab: PhiScriptingTab? {
        guard let session = displayedSession,
              let focusingTab = session.browserState.focusingTab,
              session.browserState.tabs.contains(where: { $0.guid == focusingTab.guid }) else {
            return nil
        }
        return PhiScriptingTab(tab: focusingTab, window: self)
    }

    @objc var activeTabIndex: NSNumber? {
        guard let state = displayedSession?.browserState else { return nil }
        return PhiScriptingObjectRules.activeTabIndex(
            tabIds: state.tabs.map(\.guid),
            activeTabId: state.focusingTab?.guid
        ).map { NSNumber(value: $0) }
    }
}

/// A live tab of the Space a `PhiScriptingWindow` displays, the scripting
/// `tab` class.
@MainActor
@objc(PhiScriptingTab)
final class PhiScriptingTab: NSObject {
    /// The Phi tab guid as text, like Chrome and `list tabs`: guids pass
    /// AppleScript's 29-bit integer range and would come back as reals.
    @objc let uniqueID: String
    private weak var tab: Tab?
    fileprivate let window: PhiScriptingWindow

    init(tab: Tab, window: PhiScriptingWindow) {
        self.tab = tab
        self.uniqueID = String(tab.guid)
        self.window = window
        super.init()
    }

    nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let windowDescription = window.classDescription as? NSScriptClassDescription else {
            return nil
        }
        return NSUniqueIDSpecifier(
            containerClassDescription: windowDescription,
            containerSpecifier: window.objectSpecifier,
            key: PhiScriptingObjectRules.windowTabsKey,
            uniqueID: uniqueID as NSString
        )
    }

    @objc var title: String? {
        tab?.title
    }

    @objc(URL) var urlString: String? {
        tab?.url.map(URLProcessor.phiBrandEnsuredUrlString)
    }

    /// Mirrors Chromium's `WebContents::IsLoading()` through the tab's
    /// wrapper; false for a tab without live web contents.
    @objc var loading: Bool {
        tab?.isLoading ?? false
    }
}

/// The application's `window` elements, keyed by
/// `PhiScriptingObjectRules.applicationWindowsKey` in Phi.sdef in place of
/// AppKit's `orderedWindows`, which would list every panel and Kiosk window.
extension PhiApplication {
    @objc var scriptingWindows: [PhiScriptingWindow] {
        PhiScriptingWindow.liveWindows()
    }

    @objc(valueInScriptingWindowsWithUniqueID:)
    func valueInScriptingWindows(withUniqueID uniqueID: Any) -> PhiScriptingWindow? {
        guard let windowId = PhiScriptingObjectRules.integerUniqueID(uniqueID) else {
            AppLogDebug("[PhiScripting] window lookup with a non-integer id")
            return nil
        }
        return PhiScriptingWindow.liveWindow(withUniqueID: windowId)
    }
}

/// Runs a scripted write, turning a thrown error into the command's script
/// error. Cocoa scripting sets properties through KVC, so setters report on
/// the current command.
private func performScriptWrite(
    _ command: NSScriptCommand? = NSScriptCommand.current(),
    _ write: () throws -> Void
) {
    do {
        try write()
    } catch {
        (error as? PhiScriptingObjectError ?? .operationFailed).report(to: command)
    }
}

extension PhiScriptingWindow {
    fileprivate func liveNativeWindow() throws -> NSWindow {
        guard let nativeWindow else { throw PhiScriptingObjectError.windowClosed }
        return nativeWindow
    }

    /// Tabs may only be changed in a window that shows a normal user Space.
    fileprivate func userSession() throws -> SpaceSessionWindowController {
        _ = try liveNativeWindow()
        guard showsUserSpace else { throw PhiScriptingObjectError.windowShowsPrivateSpace }
        guard let displayedSession else { throw PhiScriptingObjectError.operationFailed }
        return displayedSession
    }

    @objc(setBoundsAsQDRect:)
    func setBoundsAsQDRect(_ value: Any?) {
        performScriptWrite {
            let window = try liveNativeWindow()
            guard let rect = PhiScriptingObjectRules.topLeftRect(fromScriptBounds: value) else {
                throw PhiScriptingObjectError.invalidBounds
            }
            guard !window.styleMask.contains(.fullScreen) else { throw PhiScriptingObjectError.fullScreen }
            let frame = PhiScriptingObjectRules.appKitFrame(
                fromTopLeftRect: rect,
                primaryScreenMaxY: PhiScriptingObjectRules.primaryScreenMaxY
            )
            window.setFrame(PhiScriptingObjectRules.frame(frame, grownTo: window.minSize), display: true)
        }
    }

    @objc(setIsMiniaturized:)
    func setIsMiniaturized(_ value: Any?) {
        performScriptWrite {
            let window = try liveNativeWindow()
            guard let minimize = PhiScriptingObjectRules.boolValue(fromScriptValue: value) else {
                throw PhiScriptingObjectError.invalidValue
            }
            guard minimize != window.isMiniaturized else { return }
            if minimize {
                guard window.isMiniaturizable else { throw PhiScriptingObjectError.operationFailed }
                window.miniaturize(nil)
            } else {
                window.deminiaturize(nil)
            }
        }
    }

    @objc(setIsZoomed:)
    func setIsZoomed(_ value: Any?) {
        performScriptWrite {
            let window = try liveNativeWindow()
            guard let zoom = PhiScriptingObjectRules.boolValue(fromScriptValue: value) else {
                throw PhiScriptingObjectError.invalidValue
            }
            guard zoom != window.isZoomed else { return }
            guard !window.styleMask.contains(.fullScreen) else { throw PhiScriptingObjectError.fullScreen }
            guard window.isZoomable else { throw PhiScriptingObjectError.operationFailed }
            window.zoom(nil)
        }
    }

    /// Selects the tab without bringing the window forward, as Chrome does.
    @objc(setActiveTabIndex:)
    func setActiveTabIndex(_ value: Any?) {
        performScriptWrite {
            let tabs = try userSession().browserState.tabs
            guard let index = (value as? NSNumber)?.intValue,
                  let position = PhiScriptingObjectRules.tabPosition(forScriptIndex: index, tabCount: tabs.count) else {
                throw PhiScriptingObjectError.invalidTabIndex
            }
            let tab = tabs[position]
            guard tab.webContentWrapper != nil else { throw PhiScriptingObjectError.operationFailed }
            tab.makeSelfActive()
        }
    }

    /// Same as the user closing the window: the shell's close cascades through
    /// Chromium, so beforeunload prompts can still keep it open.
    @objc(handlesCloseScriptCommand:)
    func handlesCloseScriptCommand(_ command: NSScriptCommand) -> Any? {
        performScriptWrite(command) {
            _ = try userSession()
            let window = try liveNativeWindow()
            guard window.styleMask.contains(.closable) else { throw PhiScriptingObjectError.operationFailed }
            AppLogInfo("[PhiScripting] closing window \(uniqueID)")
            window.performClose(nil)
        }
        return nil
    }
}

extension PhiScriptingTab {
    /// The tab while its window still shows it.
    private func liveTab(requiringWebContents: Bool = true) throws -> Tab {
        let session = try window.userSession()
        guard let tab, session.browserState.tabs.contains(where: { $0 === tab }) else {
            throw PhiScriptingObjectError.tabClosed
        }
        guard !requiringWebContents || tab.webContentWrapper != nil else {
            throw PhiScriptingObjectError.operationFailed
        }
        return tab
    }

    @objc(setURL:)
    func setURL(_ value: Any?) {
        performScriptWrite {
            let tab = try liveTab()
            let url = try PhiScriptingObjectRules.navigationURL(forScriptValue: value).get()
            tab.webContentWrapper?.navigate(toURL: url)
        }
    }

    @objc(handlesReloadScriptCommand:)
    func handlesReloadScriptCommand(_ command: NSScriptCommand) -> Any? {
        performScriptWrite(command) { try liveTab().reload() }
        return nil
    }

    @objc(handlesGoBackScriptCommand:)
    func handlesGoBackScriptCommand(_ command: NSScriptCommand) -> Any? {
        performScriptWrite(command) {
            let tab = try liveTab()
            if tab.webContentWrapper?.canGoBack == true {
                tab.goBack()
            }
        }
        return nil
    }

    @objc(handlesGoForwardScriptCommand:)
    func handlesGoForwardScriptCommand(_ command: NSScriptCommand) -> Any? {
        performScriptWrite(command) {
            let tab = try liveTab()
            if tab.webContentWrapper?.canGoForward == true {
                tab.goForward()
            }
        }
        return nil
    }

    @objc(handlesStopScriptCommand:)
    func handlesStopScriptCommand(_ command: NSScriptCommand) -> Any? {
        performScriptWrite(command) { try liveTab().stopLoading() }
        return nil
    }

    @objc(handlesCloseScriptCommand:)
    func handlesCloseScriptCommand(_ command: NSScriptCommand) -> Any? {
        performScriptWrite(command) { try liveTab(requiringWebContents: false).close() }
        return nil
    }
}

/// `make new tab` and `make new window`. The request is resolved while the
/// command is current; the object is then created, which in Phi is
/// asynchronous, and named once it appears.
@MainActor
enum PhiScriptingCreation {
    enum Request {
        case tab(window: PhiScriptingWindow, session: SpaceSessionWindowController, url: String)
        case window
    }

    /// The new object's specifier, nil (missing value) when it did not appear
    /// in time, or an error.
    typealias Completion = @MainActor (Result<NSScriptObjectSpecifier?, PhiScriptingObjectError>) -> Void

    private static let tabPollInterval: TimeInterval = 0.1
    private static let tabPollAttempts = 20

    static func request(
        for classDescription: NSScriptClassDescription,
        at location: Any?,
        properties: [String: Any]
    ) throws -> Request {
        switch classDescription.implementationClassName {
        case NSStringFromClass(PhiScriptingTab.self):
            let window = try targetWindow(at: location, for: classDescription)
            let session = try window.userSession()
            let url = try properties["URL"].map {
                try PhiScriptingObjectRules.navigationURL(forScriptValue: $0).get()
            } ?? PhiScriptingObjectRules.newTabURL
            return .tab(window: window, session: session, url: url)
        case NSStringFromClass(PhiScriptingWindow.self):
            if let error = PhiScriptingObjectRules.windowModeError(forScriptValue: properties["mode"]) {
                throw error
            }
            return .window
        default:
            throw PhiScriptingObjectError.unsupportedClass
        }
    }

    static func perform(_ request: Request, completion: @escaping Completion) {
        switch request {
        case let .tab(window, session, url):
            let state = session.browserState
            let existingTabIds = Set(state.tabs.map(\.guid))
            guard PhiScriptingDependencies.createLiveTabStrictly(url, windowId: session.windowId) else {
                completion(.failure(.operationFailed))
                return
            }
            AppLogDebug("[PhiScripting] made a tab in window \(window.uniqueID)")
            waitForCreatedTab(
                in: window,
                state: state,
                existingTabIds: existingTabIds,
                attemptsRemaining: tabPollAttempts,
                completion: completion
            )
        case .window:
            var didComplete = false
            let result = PhiScriptingDependencies.createLiveWindow(spaceId: nil, address: nil) { creation in
                guard !didComplete else { return }
                didComplete = true
                switch creation {
                case .ready(let systemWindowId):
                    completion(.success(PhiScriptingWindow.liveWindow(withUniqueID: systemWindowId)?.objectSpecifier))
                case .pending:
                    completion(.success(nil))
                case .failed:
                    completion(.failure(.operationFailed))
                }
            }
            if result == .failed, !didComplete {
                didComplete = true
                completion(.failure(.operationFailed))
            }
        }
    }

    /// No `at` means the front window. A location names its window directly
    /// (`at window 1`), through its tabs (`at end of tabs of window 1`) or
    /// through one tab (`at after tab 2 of window 1`); the new tab still goes
    /// where Phi places new tabs.
    private static func targetWindow(
        at location: Any?,
        for classDescription: NSScriptClassDescription
    ) throws -> PhiScriptingWindow {
        var specifier: NSScriptObjectSpecifier?
        switch location {
        case nil:
            guard let frontWindow = PhiScriptingWindow.liveWindows().first else {
                throw PhiScriptingObjectError.noWindow
            }
            return frontWindow
        case let window as PhiScriptingWindow:
            return window
        case let positional as NSPositionalSpecifier:
            positional.setInsertionClassDescription(classDescription)
            positional.evaluate()
            if let window = positional.insertionContainer as? PhiScriptingWindow {
                return window
            }
            specifier = positional.objectSpecifier
        case let objectSpecifier as NSScriptObjectSpecifier:
            specifier = objectSpecifier
        default:
            throw PhiScriptingObjectError.invalidLocation
        }
        while let current = specifier {
            switch current.objectsByEvaluatingSpecifier {
            case let window as PhiScriptingWindow:
                return window
            case let tab as PhiScriptingTab:
                return tab.window
            default:
                specifier = current.container
            }
        }
        throw PhiScriptingObjectError.invalidLocation
    }

    private static func waitForCreatedTab(
        in window: PhiScriptingWindow,
        state: BrowserState,
        existingTabIds: Set<Int>,
        attemptsRemaining: Int,
        completion: @escaping Completion
    ) {
        if let tabId = PhiScriptingObjectRules.createdTabId(
            before: existingTabIds,
            after: state.tabs.map(\.guid),
            focusedTabId: state.focusingTab?.guid
        ), let tab = state.tabs.first(where: { $0.guid == tabId }) {
            completion(.success(PhiScriptingTab(tab: tab, window: window).objectSpecifier))
            return
        }
        guard attemptsRemaining > 0 else {
            AppLogWarn("[PhiScripting] the tab made in window \(window.uniqueID) could not be identified in time")
            completion(.success(nil))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + tabPollInterval) { [weak state] in
            guard let state else {
                completion(.success(nil))
                return
            }
            waitForCreatedTab(
                in: window,
                state: state,
                existingTabIds: existingTabIds,
                attemptsRemaining: attemptsRemaining - 1,
                completion: completion
            )
        }
    }
}
