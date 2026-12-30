// Small substitute for the Cocoa launcher and native Chromium objects.
import Foundation

class BrowserWindowControllersManager {
    static let shared = BrowserWindowControllersManager()
    var window: BrowserWindowControllersManager? { self }
    var isVisible = true
    func orderOut(_ sender: Any?) { isVisible = false }
    var windowId = 123
    var browserState: BrowserWindowControllersManager { self }
    let focusingTab: Int? = 1
    func getAllWindows() -> [BrowserWindowControllersManager] { [self] }
}

class ChromiumLauncher {
    static func sharedInstance() -> ChromiumLauncher { ChromiumLauncher() }
    var bridge: Int? { 1 }
}

#if !CHECK_NATIVE_BRIDGE
func trace(_ event: String) {
    FileHandle.standardError.write(Data((event + "\n").utf8))
}

class Pool {
    deinit { trace("released") }
}
class Child {
    let id: String
    var connected = true
    init(_ id: String) { self.id = id }
}
func PhiConnectAthenaPool() -> Any? {
    #if PHI_DOCUMENT_HOST
    precondition(BrowserWindowControllersManager.shared.isVisible)
    #else
    precondition(!BrowserWindowControllersManager.shared.isVisible)
    #endif
    trace("connected")
    return Pool()
}
typealias PhiDocumentSend = (String, Data, @escaping (Data?) -> Void) -> Void
func PhiOpenDevelopmentView(_ pool: Any, _ address: String, _ bootstrap: String,
                            _ send: @escaping PhiDocumentSend, _ service: String,
                            _ width: Int32, _ height: Int32) -> Any? {
    guard CommandLine.arguments.contains("--verified-debug-host") else { return nil }
    trace("development \(bootstrap.utf8.count)")
    return PhiOpenAthenaView(pool, address, nil, send, service, false, width, height)
}
func PhiOpenAthenaView(_ pool: Any, _ address: String, _ playerURL: String?,
                       _ send: @escaping (String, Data, @escaping (Data?) -> Void) -> Void, _ service: String,
                       _ reader: Bool, _ width: Int32, _ height: Int32) -> Any? {
    precondition(pool is Pool && service.hasPrefix("com.phibrowser.athena.view."))
    let id = String(service.suffix(36))
    trace("open \(id) \(reader) \(width) \(height)")
    if address.hasSuffix("?reject") { return nil }
    let child = Child(id)
    if address.hasSuffix("?lost") { child.connected = false }
    if address.hasSuffix("?send") {
        send("resource", Data("index.html".utf8)) { response in
            trace("reply \(id) \(response?.count ?? -1)")
        }
    }
    return child
}
func PhiPushAthenaEvent(_ child: Any, _ json: String) -> Bool {
    trace("event \((child as! Child).id) \(json)")
    return json != "reject"
}
func PhiPairedViewConnected(_ child: Any) -> Bool { (child as! Child).connected }
func PhiResizeGuest(_ child: Any, _ width: Int32, _ height: Int32) -> Bool {
    let page = child as! Child
    trace("resize \(page.id) \(width) \(height)")
    if width == 17 { page.connected = false }
    if (19...21).contains(width) {
        let center = NotificationCenter.default
        if width != 19 {
            center.post(name: .init("PhiWillTryToTerminateApplicationNotification"), object: nil)
        }
        if width == 21 {
            center.post(name: .init("PhiDidCancelTerminateApplicationNotification"), object: nil)
        }
        BrowserWindowControllersManager.shared.windowId = 0
        trace("shell gone")
    }
    return width != 18
}
func PhiDetachGuest(_ child: Any) -> Bool {
    trace("detach \((child as! Child).id)")
    return true
}
#endif
