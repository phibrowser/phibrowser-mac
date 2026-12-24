// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if ATHENA_CANARY_TRIAL
/// The names a browser that runs Athena in place of Phi Sentinel pairs with.
/// `NIGHTLY_BUILD` already selects the client's auth, API and sync hosts, so
/// it selects the pair too: the Canary trial has it, the 3.0 RC does not.
/// See docs/companion-apps.md.
enum AthenaPairIdentity {
    #if NIGHTLY_BUILD
    static let bundleIdentifier = "com.phibrowser.canary.athena"
    /// Also the base name of the bundle and of the embedded package.
    static let appName = "Athena Canary"
    /// `AthenaChannel` in the companion's Info.plist.
    static let channel = "canary"
    static let browserName = "Phi Canary"
    static let pageGuestIdentifier = "com.phibrowser.canary.Mac.page-guest"
    static let updateFeedURL = "https://ota.phibrowser.com/phi-athena-canary-nightly/appcast/PhiBrowserMacUpdate.xml"
    #else
    static let bundleIdentifier = "com.phibrowser.athena"
    static let appName = "Athena"
    static let channel = "release"
    static let browserName = "Phi"
    static let pageGuestIdentifier = "com.phibrowser.Mac.page-guest"
    static let updateFeedURL = "https://ota.phibrowser.com/phi-rc/appcast/PhiBrowserMacUpdate.xml"
    #endif
}
#endif
