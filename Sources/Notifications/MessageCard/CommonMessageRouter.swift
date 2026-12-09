// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

final class CommonMessageRouter {
    static let shared = CommonMessageRouter()
    private let messanger: ExtensionMessagingProtocol
    
    init(messanger: ExtensionMessagingProtocol = ExtensionMessaging.shared) {
        self.messanger = messanger
    }

    func handle(_ context: ExtensionMessageContext) -> String? {
        switch context.type {
        case "getAuth0Profile":
            handleAuth0ProfileRequest(context)
            return nil
        case "getWindowTheme":
            WindowThemeMessageRouter.shared.handleGetWindowTheme(context)
            return nil
        default:
            AppLogDebug("[CommonMessage] Unhandled message type: \(context.type)")
            return nil
        }
    }
    
    private func handleAuth0ProfileRequest(_ context: ExtensionMessageContext) {
        guard ApplicationState.shared.isAuthenticated else {
            messanger.sendError(
                "Login required",
                requestId: context.requestId
            )
            return
        }

        Task {
            // Core is the authority for the account profile. This reads the
            // per-account cache and fetches from Core when it is empty.
            let profile = await AccountController.shared.currentProfile()

            // Core unreachable: the ID token still identifies the user.
            var tokenIdentity: User?
            if profile == nil {
                await AuthManager.shared.refreshAuthStatus()
                tokenIdentity = AuthManager.shared.currentCredentials
                    .map(AuthManager.retriveUserInfo(from:))
            }

            guard let info = Self.auth0ProfilePayload(
                      coreProfile: profile,
                      tokenIdentity: tokenIdentity
                  ),
                  let data = try? JSONEncoder().encode(info),
                  let json = String(data: data, encoding: .utf8) else {
                messanger.sendError("Retrive user info failed", requestId: context.requestId)
                return
            }
            messanger.sendResponse(json, requestId: context.requestId)
        }
    }

    /// Builds the `getAuth0Profile` response. `picture` only ever comes from
    /// Core: the ID token carries the avatar URL Auth0 stored at the account's
    /// last upload, and Core answers 404 for that URL when it is the old
    /// user-ID form. Without a Core profile the picture is left empty
    /// rather than pointing callers at an image that may not exist.
    static func auth0ProfilePayload(
        coreProfile: Profile?,
        tokenIdentity: User?
    ) -> [String: String]? {
        if let coreProfile {
            return [
                "name": coreProfile.name,
                "email": coreProfile.email,
                "picture": coreProfile.picture
            ]
        }
        guard let tokenIdentity else { return nil }
        return [
            "name": tokenIdentity.name ?? "",
            "email": tokenIdentity.email ?? "",
            "picture": ""
        ]
    }
    
}
