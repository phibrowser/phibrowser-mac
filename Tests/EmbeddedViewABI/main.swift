// Compile against Athena's real preflight and host checks. The framework is
// absent, so its class and protocol must remain discoverable only at runtime.
import Foundation

func require(_ ok: Bool, _ message: String) {
    if !ok {
        print(message)
        exit(1)
    }
}

let provider = "PhiEmbeddedViewBridge"
let contract = "PhiEmbeddedViewBridgeProtocol"
require(NSClassFromString(provider) == nil && NSProtocolFromString(contract) == nil,
        "The browser declared the framework's runtime identity")

// Only these three calls are made during negotiation. Give the remaining
// selectors their compiled protocol encodings without implementing a browser.
final class Probe: NSObject {
    @objc class func bridgeABIVersion() -> UInt { 1 }
    @objc class func bridgeCapabilities() -> UInt {
        UInt(PhiGuestInheritedChannel | PhiGuestDocumentPool | PhiGuestPairedSurface)
    }
    @objc class func configurePeerIdentifier(_ identifier: NSString) -> Bool { true }
}

let expected = PhiGuestViewProvider.self as Protocol
let unused = imp_implementationWithBlock({ fatalError("Unexpected bridge invocation") } as @convention(block) () -> Void)
var markers = [provider, contract]
for instance in [false, true] {
    var count: UInt32 = 0
    let list = protocol_copyMethodDescriptionList(expected, true, instance, &count)
    defer { free(list) }
    let target: AnyClass = instance ? Probe.self : object_getClass(Probe.self)!
    for method in UnsafeBufferPointer(start: list, count: Int(count)) {
        let selector = method.name!
        // Release preflight intentionally accepts a framework without developer support.
        let name = NSStringFromSelector(selector)
        if name != "openDevelopmentView:bootstrap:send:service:width:height:" { markers.append(name) }
        class_addMethod(target, selector, unused, method.types)
        let receiver: AnyObject = instance ? Probe() : Probe.self
        require(PhiGuestMethodMatches(receiver, selector), "Signature mismatch for \(selector)")
    }
}
require(PhiNativeABI.configure(Probe.self, identifier: "fixture"), "Host rejected Chromium's ABI or capabilities")
require(PhiNativeABI.canInvalidate(Probe()), "Host rejected Chromium's invalidation method")

let switches = Data("--athena-page-guest\0--athena-multi-page\0".utf8)
func accepts(_ names: [String]) -> Bool {
    let framework = Data(names.flatMap { ($0 + "\0").utf8 })
    return (try? PhiRuntime.checkCapabilities(framework: framework, guest: switches)) != nil
}
require(accepts(markers), "Athena requires markers missing from the public header")
for marker in markers {
    require(!accepts(markers.filter { $0 != marker }), "Athena skipped the required marker \(marker)")
}
print("Embedded view ABI matches Athena (\(markers.count - 2) methods)")
