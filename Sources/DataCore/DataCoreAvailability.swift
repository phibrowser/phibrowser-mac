// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// What the app shows of the core's availability (docs/phi-data-core.md,
/// "Profiles", R4). A store follows the device's native Profiles: a Profile
/// that the device no longer lists is unavailable in the store, with its
/// Spaces kept and shown unavailable (`profileAvailable`), and it is
/// available again when the device lists it again. The app hides what the
/// core says is unavailable and nothing else: a native Profile that the store
/// does not know yet stays shown until the store takes it in.
enum DataCoreAvailability {
    /// The Profiles that the core holds as unavailable. None while the family
    /// is not loaded: the pickers then show the native list as it is.
    static func unavailableProfiles(_ list: DataCoreProfileList?) -> Set<String> {
        Set(list?.profiles.filter { !$0.available }.map(\.id) ?? [])
    }

    /// The Spaces of the strip whose Profile is unavailable: the strip, the
    /// switchers and every reader of `SpaceManager.spaces` leave them out.
    static func unavailableSpaces(_ strip: DataCoreSpaceStrip?) -> Set<String> {
        Set(strip?.spaces.filter { !$0.profileAvailable }.map(\.id) ?? [])
    }

    /// The unavailable Profiles of every loaded Profile list of the mount's
    /// current read model; none without a model (before the mount, after its
    /// close). `models` publishes on the main thread
    /// (`AccountDataCore.readModels`).
    static func profileUpdates(models: AnyPublisher<DataCoreReadModel?, Never>) -> AnyPublisher<Set<String>, Never> {
        models
            .map { model -> AnyPublisher<Set<String>, Never> in
                guard let model else { return Just([]).eraseToAnyPublisher() }
                let published = MainActor.assumeIsolated { model.published }
                return published
                    .filter { $0 == .profiles }
                    .map { _ in () }
                    .prepend(())
                    .compactMap { [weak model] _ -> Set<String>? in
                        guard let model else { return nil }
                        return MainActor.assumeIsolated {
                            model.profiles.map { unavailableProfiles($0) }
                        }
                    }
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .eraseToAnyPublisher()
    }
}

/// Where the app lands when Spaces become unavailable (the coordinator's
/// decision Q6 under open point 21 of the core's M5 plan): when the default
/// Space's Profile is absent, the first available Space; when no available
/// Space is left, a new Space for `Default`. The core keeps the default role
/// where it is, so the holder is the default again once its Profile returns;
/// no role is written.
enum DataCoreSpaceFallback: Equatable {
    /// The holder of the default role is available, or not in the strip (as
    /// before the account's first rows): the role stands as the core holds it.
    case holder(String)
    /// The holder's Profile is unavailable: the first available user Space,
    /// in the strip's order, is the app's default Space.
    case firstAvailable(String)
    /// No user Space is available: the app creates one for this Profile.
    case create(profile: String)
    /// Nothing to decide: the strip or the Profiles are not loaded, the strip
    /// holds no user Space (before the first rows, whose default Space the
    /// first rows make), or no Profile is available to create one for.
    case none

    /// The native ID of the default Profile.
    static let defaultProfile = "Default"

    /// The decision over the read model's rows. `isUserSpace` says which
    /// Spaces of the strip can be the default (not an agent's);
    /// `excludedProfiles` are Profiles that a new Space must not take (the
    /// agent's fallback Profile, by the app's own rule). A Profile that the
    /// store keeps on this device only (`deviceOnly`) never takes it either.
    static func decide(strip: DataCoreSpaceStrip?, profiles: DataCoreProfileList?,
                       isUserSpace: (DataCoreSpaceValue) -> Bool,
                       excludedProfiles: Set<String> = []) -> DataCoreSpaceFallback {
        guard let strip else { return .none }
        let user = strip.spaces.filter(isUserSpace)
        guard !user.isEmpty else { return .none }
        if let first = user.first(where: \.profileAvailable) {
            guard let holder = strip.spaces.first(where: { $0.id == strip.defaultSpace }),
                  !holder.profileAvailable else { return .holder(strip.defaultSpace) }
            return .firstAvailable(first.id)
        }
        // Not loaded: no Profile can be chosen yet.
        guard let profiles else { return .none }
        let available = profiles.profiles.filter {
            $0.available && !$0.deviceOnly && !excludedProfiles.contains($0.id)
        }
        // `Default` first, as Q6 says; when the device has no `Default`, the
        // first available Profile in the core's order (the implementer's
        // choice for the case that Q6 does not name).
        guard let profile = available.first(where: { $0.id == defaultProfile }) ?? available.first else {
            return .none
        }
        return .create(profile: profile.id)
    }

    /// The Space that the app takes as the default, or nil to keep the role
    /// that the strip names.
    var defaultSpace: String? {
        switch self {
        case .holder(let space), .firstAvailable(let space): return space
        case .create, .none: return nil
        }
    }
}
