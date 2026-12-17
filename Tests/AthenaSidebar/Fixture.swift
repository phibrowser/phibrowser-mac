import Foundation
import Combine
func AppLogInfo(_ value: String) {}
final class AgentCDPListener {
    static let shared = AgentCDPListener()
    func authorizeTemporaryDriver(host: pid_t, runner: pid_t, driver: pid_t) -> Bool { false }
}


// No AppKit, actual profile, socket or Chromium process in this check.
enum ChromiumBrowserType: UInt { case normal, incognitoSpace }
struct PhiBrowserProfile { var profileId: String; var displayName: String }
enum ProfileManager {
    static func readProfiles() -> [PhiBrowserProfile]? {
        [.init(profileId: "Default", displayName: "Personal"), .init(profileId: "Profile 2", displayName: "Work")]
    }
    static func userAssignableProfiles(in profiles: [PhiBrowserProfile]) -> [PhiBrowserProfile] { profiles }
}
func PhiSupportsPairedSurface() -> Bool { false }
func PhiResizeGuest(_ session: AnyObject, _ w: Int32, _ h: Int32) -> Bool { true }
final class AgentUserSpaceDriveRegistry {
    static let shared = AgentUserSpaceDriveRegistry()
    let driveStateChanged = PassthroughSubject<Int, Never>()
    var driver: Int? {
        didSet {
            if let oldValue { driveStateChanged.send(oldValue) }
            if let driver { driveStateChanged.send(driver) }
        }
    }
    var reclaimed: [Int] = []
    var held: Int?
    var protected: Int?
    func isReclaimed(tabId: Int) -> Bool { protected == tabId }
    func authorizeAfterDisconnect(tabId: Int) {
        if protected == tabId && held == nil { protected = nil }
    }
    var handBacks: [Int] = []
    func isReclaimedWithDriver(tabId: Int) -> Bool { held == tabId }
    func handBack(tabId: Int) {
        precondition(driver == nil && held == tabId)
        protected = nil
        handBacks.append(tabId)
        held = nil
        driver = tabId
    }
    func takeControl(tabId: Int) {
        precondition(tabId == driver)
        protected = tabId
        reclaimed.append(tabId)
        held = tabId
        driver = nil
    }
    func isDriven(tabId: Int) -> Bool { driver == tabId }
}
final class Tab {
    let guid: Int
    let windowId: Int
    var profileId: String?
    @Published var url: String?
    var title = "Example"
    var isPinnedOrInDB = false
    var groupToken: String?
    var isLentToAthena = false
    func setAsActiveTab() {}
    @Published var isLoading = false
    var canGoBack = true, canGoForward = true
    var devToolsAttached = false, isInContentFullscreen = false
    var devToolsTargetId: String? { String(guid) }
    let webContentView: NativeView? = NativeView()
    var webContentWrapper: Tab? { self }
    var operations = [String]()
    init(_ id: Int, _ profile: String, _ url: String, guid: Int? = nil) {
        windowId = id
        self.guid = guid ?? 100 + id
        profileId = profile
        self.url = url
    }
    func navigate(toURL: String) { url = toURL }
    func goBack() { operations.append("back") }
    func goForward() { operations.append("forward") }
    func reload() { operations.append("reload") }
    func stopLoading() { operations.append("stop") }
    func close() { operations.append("close") }
}
final class NSSavePanel {
    var collectionBehavior: Set<Behavior> = []
    enum Behavior { case fullScreenAuxiliary }
    var cancelled = false
    func cancel(_ sender: Any?) { cancelled = true }
    func orderFrontRegardless() {}
    func makeKeyAndOrderFront(_ sender: Any?) {}
}
final class NSWorkspace {
    static let shared = NSWorkspace()
    var frontmostApplication: NSWorkspace? { self }
    var processIdentifier: pid_t = 123
}
final class NSWindow {
    var isVisible = false
    func close() {}
    func makeKeyAndOrderFront(_ sender: Any?) { isVisible = true }
    func orderOut(_ sender: Any?) { isVisible = false }
    func orderFront(_ sender: Any?) { isVisible = true }
    var focusedPage = false
    func makeFirstResponder(_ value: Any?) { focusedPage = value != nil }
}
class App { func activate(ignoringOtherApps: Bool) {} }
final class PhiBackgroundApplication: App { func activateFilePanel(_ panel: NSSavePanel) {} }
let NSApp: App = App()
final class Space {
    let spaceId: String
    var profileId: String
    var isAnyAgentSpace = false
    var name: String { spaceId }
    var colorHex = "#FfBb00"
    init(_ id: String, _ profile: String) { spaceId = id; profileId = profile }
}
final class SpaceManager {
    static let shared = SpaceManager()
    static let incognitoProfileId = "PhiIncognitoSpace"
    static func isIncognitoSpaceId(_ id: String) -> Bool { id.hasPrefix("space.incognito") }
    var storeIdentifier: UUID? = UUID()
    var spaces = [Space("one", "Default"), Space("two", "Default"),
                  Space("space.incognito.test", "PhiIncognitoSpace")]
    var slots = [SpaceWindowSlot]()
    var inUse = Set<String>()
    func createIncognitoSpace() -> String {
        let id = "space.incognito." + UUID().uuidString
        spaces.append(Space(id, Self.incognitoProfileId))
        return id
    }
    func discardUnopenedSidebarSpace(_ id: String, storeID: UUID) {
        guard acceptsStoreAction(from: storeID), !inUse.contains(id) else { return }
        spaces.removeAll { $0.spaceId == id }
    }
    func acceptsStoreAction(from id: UUID? = nil) -> Bool { id == nil || id == storeIdentifier }
    func createSlot(initialSpaceId: String) -> SpaceWindowSlot {
        let slot = SpaceWindowSlot()
        slots.append(slot)
        return slot
    }
    func reclaimMintedSlot(_ slot: SpaceWindowSlot, mintedForThisAttempt: Bool) {}
}
final class SpaceWindowSlot {
    var isTearingDown = false
    var returned: String?
    var isAthenaSidebarHidden = false
    weak var visibleController: SpaceSessionWindowController?
    var windowsBySpaceId = [String: SpaceSessionWindowController]()
    @MainActor func returnSidebarSession(_ controller: SpaceSessionWindowController) -> Bool {
        guard EmbeddedTabReturn.permits(self, controller) else { return false }
        isAthenaSidebarHidden = false
        presentRequestedSession(controller)
        return true
    }

    func presentRequestedSession(_ controller: SpaceSessionWindowController) {
        precondition(!isAthenaSidebarHidden)
        returned = controller.spaceId
    }
    func spawnSidebarBrowser(space: Space, bridge: ChromiumLauncher) -> [String: Any]? {
        let mode: ChromiumBrowserType = SpaceManager.isIncognitoSpaceId(space.spaceId) ? .incognitoSpace : .normal
        let result = bridge.createBrowser(withWindowType: mode, profileId: space.profileId, hidden: true)
        let window = BrowserWindowControllersManager.shared.windows[(result!["windowId"] as! NSNumber).intValue]!
        isAthenaSidebarHidden = true
        visibleController = window as? SpaceSessionWindowController
        windowsBySpaceId[space.spaceId] = visibleController
        window.slot = self
        window.spaceId = space.spaceId
        return result
    }
}
typealias NSView = NativeView
enum WebContentHostView {
    static func isRemotelyPresented(_ view: NSView) -> Bool { view.remote }
}
final class AthenaTabCarrier {
    let sourceWindow: NSWindow?
    let panel = NSWindow()
    let page: NativeView
    let original: NativeView?
    init?(page: NativeView) {
        self.page = page
        original = page.superview
        sourceWindow = page.window
        page.window = panel
        page.superview = NativeView()
    }
    func releasePage(restoreHere: Bool) {
        precondition(!page.remote)
        page.window = sourceWindow
        page.superview = original
    }
}
final class NativeView {
    lazy var superview: NativeView? = NativeView()
    var isHiddenOrHasHiddenAncestor = false
    var remote = false
    func isDescendant(of view: NSView) -> Bool { superview === view }
    weak var window: NSWindow?
    func layoutSubtreeIfNeeded() {}
}
final class SpaceSessionWindowController: BrowserWindowController {
    var isPresentedOrLegacy = true
    var mainSplitViewController: SpaceSessionWindowController { self }
    let view = NativeView()
    var mounts = 0
    func phiHandleRestoreFromMinimized() {
        mounts += 1
        focusingTab?.webContentView?.window = window
    }
}
class BrowserWindowController {
    var slot: SpaceWindowSlot?
    var spaceId = ""
    var window: NSWindow? { lifecycleWindow }
    let windowId: Int
    let profileId: String
    let browserType: ChromiumBrowserType
    var browserState: BrowserWindowController { self }
    let lifecycleWindow: NSWindow? = NSWindow()
    var isIncognito: Bool { browserType == .incognitoSpace }
    var isAgentSpace = false, isKioskWindow = false
    var contentSurfaceView: Int?
    var athenaNewTabPending = false
    var tabs = [Tab]() {
        didSet {
            if tabs.contains(where: { !$0.isLentToAthena }) { athenaNewTabPending = false }
        }
    }
    private weak var selected: Tab?
    var focusingTab: Tab? { selected ?? tabs.first }
    var normalTabs = [Tab]()
    func updateNormalTabs() { normalTabs = tabs.filter { !$0.isLentToAthena } }
    func focusTabWithTabId(_ id: Int) {
        selected = tabs.first(where: { $0.guid == id && !$0.isLentToAthena })
    }
    struct Split { var tabIds: [Int] }
    var splits = [Split]()
    init(_ id: Int, _ profile: String, _ type: ChromiumBrowserType) {
        windowId = id
        profileId = profile
        browserType = type
    }
    var hostCloseCount = 0
    func closeChromiumWindow() { hostCloseCount += 1; tabs.removeAll() }
}
final class BrowserWindowControllersManager {
    static let shared = BrowserWindowControllersManager()
    var windows = [Int: BrowserWindowController]()
    func getAllWindows() -> [BrowserWindowController] { Array(windows.values) }
    func controller(for id: Int) -> BrowserWindowController? { windows[id] }
}
final class ChromiumLauncher {
    static let shared = ChromiumLauncher()
    static func sharedInstance() -> ChromiumLauncher { shared }
    var bridge: ChromiumLauncher? { self }
    func markWindowRecordsNothing(onClose: Int64) {}
    func ensureIncognitoSpaceProfileLoaded(_ loaded: (Bool) -> Void) { loaded(true) }
    func ensureProfileLoaded(_ profile: String, completion: (Bool) -> Void) { completion(true) }
    func createBrowser(withWindowType type: ChromiumBrowserType, profileId: String, hidden: Bool) -> [String: Any]? {
        precondition(hidden)
        let manager = BrowserWindowControllersManager.shared
        let id = manager.windows.count + 1
        manager.windows[id] = SpaceSessionWindowController(id, profileId, type)
        return ["windowId": NSNumber(value: id), "window": manager.windows[id]!.lifecycleWindow!,
                "profileId": profileId, "windowType": NSNumber(value: type.rawValue)]
    }
    var relocated = [Int]()
    func moveTabsToNewWindow(withWindowId windowId: Int64, tabIds: [NSNumber]) {
        guard let window = BrowserWindowControllersManager.shared.controller(for: Int(windowId)) else { return }
        let ids = tabIds.map(\.intValue)
        relocated.append(contentsOf: ids)
        window.tabs.removeAll { ids.contains($0.guid) }
    }
    func createNewTabStrictly(withUrl url: String, windowId: Int64, focusAfterCreate: Bool) -> Bool {
        guard let window = BrowserWindowControllersManager.shared.controller(for: Int(windowId)) else { return false }
        let guid: Int? = url == "chrome://newtab/" ? 7000 + window.tabs.count : nil
        let tab = Tab(Int(windowId), window.profileId, url, guid: guid)
        window.tabs.append(tab)
        window.updateNormalTabs()
        if focusAfterCreate { window.focusTabWithTabId(tab.guid) }
        return true
    }
}
final class AgentDirectConnection {
    var agentPid: pid_t? = 123
    struct Driver { let host: pid_t }
    var athenaDriver: Driver?
    var events: [(String,String)] = []
    func sendEvent(type: String, payloadJson: String) { events.append((type, payloadJson)) }
    let id = UUID().uuidString
    var usedPreview = false
    var results: [Int: String] = [:]
    func sendError(clientId: Int, error: String) { results[clientId] = "error" }
    func sendResult(clientId: Int, responseJson: String) { results[clientId] = responseJson }
}
final class AgentDirectChannelRegistry {
    func hasPreview(target: String) -> Bool { false }
    func hasPreview(service: UUID) -> Bool { false }
    @MainActor var emittedMenus: [(owner: String, type: String, json: String)] = []
    @MainActor func send(type: String, payloadJson: String, connectionId: String) -> Bool {
        emittedMenus.append((connectionId, type, payloadJson))
        return true
    }
    func sidebarPeer(_ id: String) -> pid_t? { 123 }
    func isLive(connectionId: String) -> Bool { true }
}

extension EmbeddedBrowserSession {
    func related(_ peer: AgentDirectConnection, _ id: Int, _ fields: [String: Any]) {
        openRelated(peer, clientID: id, fields: fields)
    }

    func disconnect(_ client: AgentDirectConnection) { disconnect(client.id) }

    func send(_ peer: AgentDirectConnection, _ id: Int, _ op: String, _ fields: [String: Any]) {
        let command = SidebarCommand(type: SidebarCommand.prefix + op, fields: fields)!
        receive(peer, clientID: id, command: command)
    }
}

@MainActor
enum ApplicationState {
    static var isTemporarySpace = false
    static var mayPromote = true
    static var promotions = 0
    static func promoteAthenaBrowser() -> Bool {
        promotions += 1
        return mayPromote
    }
}

class EmbeddedTabHost {
    let request: EmbeddedViewRequest
    let session = NSObject()
    let view: NativeView!
    init?(request: EmbeddedViewRequest, requester: String, driver: String, tab: Tab) {
        guard let view = tab.webContentView, view.window != nil, !view.remote,
              request.serviceName == "com.phibrowser.athena.view." + request.attachmentId.uuidString.lowercased()
        else { return nil }
        self.request = request
        self.view = view
        view.remote = true
    }
    func matches(_ tab: Tab?) -> Bool { tab?.webContentView === view && view.remote }
    func restore(sameTab: Bool, activate: Bool) -> Bool {
        precondition(!activate && view.remote)
        view.remote = false
        return sameTab
    }
}
