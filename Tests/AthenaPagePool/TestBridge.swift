// Small substitute for the Cocoa launcher and native Chromium objects.
import Foundation

class BrowserWindowControllersManager {
    static let shared = BrowserWindowControllersManager()
    var window: BrowserWindowControllersManager? { self }
    var isVisible = true
    func orderOut(_ sender: Any?) { isVisible = false }
    let windowId = 123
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
    precondition(!BrowserWindowControllersManager.shared.isVisible)
    trace("connected")
    return Pool()
}
func PhiOpenAthenaView(_ pool: Any, _ address: String, _ token: String, _ service: String,
                       _ reader: Bool, _ width: Int32, _ height: Int32) -> Any? {
    precondition(pool is Pool && service.hasPrefix("com.phibrowser.athena.view."))
    let id = String(service.suffix(36))
    trace("open \(id) \(reader) \(width) \(height)")
    if address.hasSuffix("?reject") { return nil }
    let child = Child(id)
    if address.hasSuffix("?lost") { child.connected = false }
    return child
}
func PhiPairedViewConnected(_ child: Any) -> Bool { (child as! Child).connected }
func PhiLabResize(_ child: Any, _ width: Int32, _ height: Int32) -> Bool {
    let page = child as! Child
    trace("resize \(page.id) \(width) \(height)")
    if width == 17 { page.connected = false }
    return width != 18
}
func PhiLabDetach(_ child: Any) -> Bool {
    trace("detach \((child as! Child).id)")
    return true
}
#endif
