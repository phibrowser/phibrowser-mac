// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Combine
import Foundation
import PhiDataCore

/// The app's names of the rule targets that are not a Space ID
/// (docs/phi-data-core.md, "The URL rules").
struct DataCoreRuleTargets: Sendable {
    /// The default Space's ID (`LocalStore.defaultSpaceId`); the core's
    /// `default_space` target.
    let defaultSpace: String
    /// `LocalStore.kioskURLRuleTargetId`; the core's `kiosk` target.
    let kiosk: String
    /// `SpaceManager.incognitoRuleTargetId`; the core's `incognito` target.
    let incognito: String

    func spaceId(_ target: Phi_Host_V1_RuleTarget) -> String? {
        switch target.kind {
        case .defaultSpace?: return defaultSpace
        case .space(let id)?: return id
        case .kiosk?: return kiosk
        case .incognito?: return incognito
        case nil: return nil
        }
    }

    func target(_ spaceId: String) -> Phi_Host_V1_RuleTarget {
        var target = Phi_Host_V1_RuleTarget()
        switch spaceId {
        case defaultSpace: target.defaultSpace = Phi_Host_V1_Empty()
        case kiosk: target.kiosk = Phi_Host_V1_Empty()
        case incognito: target.incognito = Phi_Host_V1_Empty()
        default: target.space = spaceId
        }
        return target
    }
}

/// The app's routing rules from the read model.
enum DataCoreRuleRows {
    /// The core keeps no creation date of a rule for the app; nothing that
    /// reads a rule's date orders or decides by it.
    static let undated = Date(timeIntervalSince1970: 0)

    /// The rules as the app's values, or nil while the family is not loaded.
    /// The core lists the live rules grouped by target, each group in its
    /// order, so a rule's `sortOrder` is its place in its target's group, as
    /// the app's order counts inside a target. A rule whose target the app
    /// cannot name is left out.
    static func rules(_ snapshot: Phi_Host_V1_RulesSnapshot?, targets: DataCoreRuleTargets) -> [SpaceRoutingRule]? {
        guard let snapshot else { return nil }
        var places: [String: Int] = [:]
        return snapshot.rules.compactMap { row in
            guard let spaceId = targets.spaceId(row.target) else { return nil }
            let place = places[spaceId, default: 0]
            places[spaceId] = place + 1
            return SpaceRoutingRule(id: row.id, spaceId: spaceId, host: row.host,
                                    pathPrefix: row.hasPathPrefix ? row.pathPrefix : nil,
                                    askBeforeRouting: row.ask, sortOrder: place, createdDate: undated)
        }
    }

    /// Every loaded rules snapshot of the mount's current read model, from
    /// the one it holds when it becomes current; nothing without a model or
    /// before its first snapshot.
    static func updates(models: AnyPublisher<DataCoreReadModel?, Never>,
                        targets: DataCoreRuleTargets) -> AnyPublisher<[SpaceRoutingRule], Never> {
        models
            .map { model -> AnyPublisher<[SpaceRoutingRule], Never> in
                guard let model else { return Empty().eraseToAnyPublisher() }
                let published = MainActor.assumeIsolated { model.published }
                return published
                    .filter { $0 == .rules }
                    .map { _ in () }
                    .prepend(())
                    .compactMap { [weak model] _ -> [SpaceRoutingRule]? in
                        guard let model else { return nil }
                        return MainActor.assumeIsolated { rules(model.rules, targets: targets) }
                    }
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .eraseToAnyPublisher()
    }
}

/// One upsert of the app's rule editors (`LocalStore.URLRuleDraft`): a rule
/// that exists is edited, any other is created. A nil member keeps the value
/// (or, for a creation, the core's default place: appended).
struct DataCoreRuleUpsert: Equatable, Sendable {
    var id: String
    /// Host, path prefix and ask, set together; nil keeps them.
    var content: Content?
    var target: String?
    var sortOrder: Int?

    struct Content: Equatable, Sendable {
        var host: String
        var pathPrefix: String?
        var ask: Bool
    }
}

extension DataCoreSpaceWrites {
    /// Whether a rule batch took effect: `changed`, or `rulesCreated` for a
    /// batch with creations.
    static func rulesTaken(_ outcome: Phi_Host_V1_Outcome?) -> Bool {
        switch outcome?.kind {
        case .changed?, .rulesCreated?: return true
        default: return false
        }
    }
}

enum DataCoreRuleCommands {
    enum Refusal: Error, Equatable {
        /// A new rule without its content or its target.
        case incompleteCreation(String)
    }

    /// The `EditRules` batch of an edit set, against the rules that exist:
    /// an upsert of an existing rule is an edit (its `sortOrder` the index in
    /// its target), any other a creation with a new ID that the core plans;
    /// a deletion of a rule that does not exist is dropped. Nil when nothing
    /// is left to send.
    static func editRules(upserts: [DataCoreRuleUpsert], deletes: Set<String>, existing: Set<String>,
                          targets: DataCoreRuleTargets) throws -> DataCoreSpaceCommands.Fill? {
        var command = Phi_Host_V1_EditRules()
        for upsert in upserts {
            var content: Phi_Host_V1_RuleContent?
            if let value = upsert.content {
                var c = Phi_Host_V1_RuleContent()
                c.host = value.host
                if let path = value.pathPrefix { c.pathPrefix = path }
                c.ask = value.ask
                content = c
            }
            if existing.contains(upsert.id) {
                var edit = Phi_Host_V1_RuleEdit()
                edit.id = upsert.id
                if let content { edit.content = content }
                if let target = upsert.target { edit.target = targets.target(target) }
                if let index = upsert.sortOrder { edit.index = Int64(index) }
                command.edits.append(edit)
            } else {
                guard let content, let target = upsert.target else {
                    throw Refusal.incompleteCreation(upsert.id)
                }
                var create = Phi_Host_V1_RuleCreate()
                create.content = content
                create.target = targets.target(target)
                if let index = upsert.sortOrder { create.index = Int64(index) }
                command.creates.append(create)
            }
        }
        command.deletes = deletes.filter { existing.contains($0) }.sorted()
        guard !command.edits.isEmpty || !command.creates.isEmpty || !command.deletes.isEmpty else { return nil }
        let batch = command
        return { $0.editRules = batch }
    }
}

extension DataCoreSpaceWriter {
    /// Applies an edit set of the rule editors through the write path,
    /// decided against the model's rules (again after `STALE_REVISION`).
    func editRules(upserts: [DataCoreRuleUpsert], deletes: Set<String>,
                   targets: DataCoreRuleTargets) async throws -> Phi_Host_V1_Outcome? {
        var refusal: Error?
        let outcome = try await model.write(decide: {
            let existing = Set(model.rules?.rules.map(\.id) ?? [])
            do {
                return try DataCoreRuleCommands.editRules(upserts: upserts, deletes: deletes,
                                                          existing: existing, targets: targets)
            } catch {
                refusal = error
                return nil
            }
        })
        if let refusal { throw refusal }
        return outcome
    }
}
#endif
