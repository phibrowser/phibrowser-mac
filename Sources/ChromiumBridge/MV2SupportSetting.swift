// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation

/// The three bridge calls MV2 support needs, so tests can substitute a fake
/// without implementing the whole `PhiChromiumBridgeProtocol`.
protocol MV2SupportBridging {
    /// The MV2 support setting as stored in Chromium local state.
    func isMV2SupportEnabled() -> Bool
    /// Stores the setting. It never changes what the current run allows.
    func setMV2SupportEnabled(_ enabled: Bool)
    /// Whether the current run allows MV2 extensions: the setting as Chromium
    /// read it at startup.
    func isMV2SupportInEffect() -> Bool
}

/// Adapts the live Chromium bridge to `MV2SupportBridging`. Every call is
/// guarded with `responds(to:)`, so against a Chromium framework that
/// predates these methods both values read as off and writes are dropped.
struct LiveMV2SupportBridge: MV2SupportBridging {
    let bridge: any PhiChromiumBridgeProtocol

    private func supports(_ selector: Selector) -> Bool {
        (bridge as AnyObject).responds(to: selector)
    }

    func isMV2SupportEnabled() -> Bool {
        guard supports(#selector(PhiChromiumBridgeProtocol.isMV2SupportEnabled)) else {
            return false
        }
        return bridge.isMV2SupportEnabled()
    }

    func setMV2SupportEnabled(_ enabled: Bool) {
        guard supports(#selector(PhiChromiumBridgeProtocol.setMV2SupportEnabled(_:))) else {
            return
        }
        bridge.setMV2SupportEnabled(enabled)
    }

    func isMV2SupportInEffect() -> Bool {
        guard supports(#selector(PhiChromiumBridgeProtocol.isMV2SupportInEffect)) else {
            return false
        }
        return bridge.isMV2SupportInEffect()
    }
}

/// The single Mac-side accessor for MV2 support, the app-wide setting in
/// Settings > Advanced that lets MV2 extensions install and run.
///
/// The setting lives in Chromium local state, and Chromium reads it once at
/// startup, so a change applies only after Phi restarts.
/// This reads and writes it through the bridge rather than keeping a Mac-side
/// copy. While the bridge is not wired, the setting and the value in effect
/// both read as off. Views never touch the bridge directly.
final class MV2SupportSetting: ObservableObject {
    /// The stored setting, which the toggle shows.
    @Published private(set) var isEnabled: Bool
    /// Whether the current run allows MV2 extensions. Fixed for the run.
    let isInEffect: Bool

    private let bridge: MV2SupportBridging?

    init(bridge: MV2SupportBridging? = ChromiumLauncher.sharedInstance().bridge.map(LiveMV2SupportBridge.init)) {
        self.bridge = bridge
        isEnabled = bridge?.isMV2SupportEnabled() ?? false
        isInEffect = bridge?.isMV2SupportInEffect() ?? false
    }

    /// Stores the setting at once, then shows what was stored: a write the
    /// bridge cannot take leaves the toggle off.
    func setEnabled(_ enabled: Bool) {
        bridge?.setMV2SupportEnabled(enabled)
        isEnabled = bridge?.isMV2SupportEnabled() ?? false
    }
}
