// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// What the app says about the input that a store holds (core ABI 1.47;
/// docs/phi-data-core.md, "Held input (step M8)"): how many items it received and has not landed, and how many
/// changes of this Mac the account has not accepted, per reason. Counts and
/// reason names only; the core's read carries nothing else. The Sync pane
/// shows one line when anything is held, and a feedback report carries the
/// counts per reason.
struct DataCoreHeldInputSummary: Equatable, Sendable {
    /// Counts per reason, summed over the families; a reason without an
    /// item is absent.
    var inbound: [String: UInt64] = [:]
    var outbound: [String: UInt64] = [:]
    /// Held Pin input that waits for landing is left out until the next
    /// round's pull has classified it.
    var pinInputUnclassified = false

    var inboundTotal: UInt64 { inbound.values.reduce(0, +) }
    var outboundTotal: UInt64 { outbound.values.reduce(0, +) }

    static func make(_ held: Phi_Host_V1_HeldInput) -> DataCoreHeldInputSummary {
        var summary = DataCoreHeldInputSummary(pinInputUnclassified: held.pinInputUnclassified)
        for count in held.inbound where count.count > 0 {
            summary.inbound[name(count.reason), default: 0] += count.count
        }
        for count in held.outbound where count.count > 0 {
            summary.outbound[name(count.reason), default: 0] += count.count
        }
        return summary
    }

    /// A reason's stable name for a report. A reason that this build does
    /// not know keeps its number, so a count is never dropped.
    static func name(_ reason: Phi_Host_V1_InboundHold) -> String {
        switch reason {
        case .unreadable: "unreadable"
        case .unknownKind: "unknownKind"
        case .awaitingLanding: "awaitingLanding"
        case .contradictory: "contradictory"
        case .invalidPinIdentity: "invalidPinIdentity"
        case .deletionDeferred: "deletionDeferred"
        case .awaitingProfile: "awaitingProfile"
        case .awaitingPartner: "awaitingPartner"
        case .parked: "parked"
        case .pinRepair: "pinRepair"
        case .unsupportedValue: "unsupportedValue"
        case .unspecified: "unspecified"
        case .UNRECOGNIZED(let value): "unrecognized(\(value))"
        }
    }

    static func name(_ reason: Phi_Host_V1_OutboundHold) -> String {
        switch reason {
        case .stopped: "stopped"
        case .rejected: "rejected"
        case .oversized: "oversized"
        case .outcomeUnknown: "outcomeUnknown"
        case .deletionWaiting: "deletionWaiting"
        case .editWaiting: "editWaiting"
        case .unspecified: "unspecified"
        case .UNRECOGNIZED(let value): "unrecognized(\(value))"
        }
    }

    /// The Sync pane's line; nil when the store holds nothing.
    var line: String? {
        guard inboundTotal > 0 || outboundTotal > 0 else { return nil }
        return String(format: NSLocalizedString("sync.core.held.line",
                                                value: "Waiting to sync: %lld from your account, %lld from this Mac",
                                                comment: "Sync settings - how many items the store holds, received and not applied, and changed here and not accepted"),
                      Int64(clamping: inboundTotal), Int64(clamping: outboundTotal))
    }

    /// `reason=count` pairs in name order, joined by commas; `none` without
    /// a count. For a feedback report.
    static func metadata(_ counts: [String: UInt64]) -> String {
        guard !counts.isEmpty else { return "none" }
        return counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }

    /// The members of a feedback report.
    var feedbackMetadata: [String: String] {
        ["sync_held_inbound": Self.metadata(inbound),
         "sync_held_outbound": Self.metadata(outbound),
         "sync_held_pin_unclassified": pinInputUnclassified ? "true" : "false"]
    }
}

/// The latest summary of one account's mount: written after each read,
/// cleared with the mount. Any thread.
final class DataCoreHeldInputCache: @unchecked Sendable {
    private let lock = NSLock()
    private var current: DataCoreHeldInputSummary?

    init() {}

    var summary: DataCoreHeldInputSummary? { lock.withLock { current } }

    func set(_ summary: DataCoreHeldInputSummary?) { lock.withLock { current = summary } }
}
