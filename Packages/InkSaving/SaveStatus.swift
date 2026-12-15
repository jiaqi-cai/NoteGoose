// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The primary message for one notebook. Library-wide risks to volatile
/// strokes take precedence over a paused file transfer in the current tab.
public enum SaveStatus: Equatable, Sendable {
    case storageFull, memoryOnly, syncBlocked, journaled, quarantined(Int)
    case unsaved(Int), pendingSync, saved

    public init(storageFull: Bool, health: InkSaveQueue.Health, blocked: Bool, quarantined: Int,
                unsaved: Int, publishing: Bool) {
        if storageFull { self = .storageFull }
        else if health == .degraded(.memoryOnly) { self = .memoryOnly }
        else if blocked { self = .syncBlocked }
        else if health == .degraded(.journaled) { self = .journaled }
        else if quarantined > 0 { self = .quarantined(quarantined) }
        else if unsaved > 0 { self = .unsaved(unsaved) }
        else if publishing { self = .pendingSync }
        else { self = .saved }
    }

    public var needsAttention: Bool {
        switch self {
        case .storageFull, .memoryOnly, .syncBlocked, .journaled, .quarantined: true
        case .unsaved, .pendingSync, .saved: false
        }
    }
}
