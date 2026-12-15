//
//  QoSMetrics.swift
//  VideoStreamTracker
//
//  Dropped frames and live latency for `heartbeat` and `stopped` (EPAS 0.8.0, #72).
//  Pure helpers, kept free of AVPlayer so they can be unit-tested directly.
//

import Foundation

internal enum QoSMetrics {
    /// Payload keys that only an EPAS 0.8.0+ eventsink accepts.
    static let keys: Set<String> = ["droppedFrames", "totalFrames", "liveLatencyMs"]

    /// Sum of an item's access log `numberOfDroppedVideoFrames` values. AVFoundation reports a
    /// negative value when the count is unknown; those are skipped. Returns nil when there is no
    /// known value at all, so the field is omitted rather than sent as 0.
    static func droppedFrames(fromAccessLogValues values: [Int]) -> Int? {
        let known = values.filter { $0 >= 0 }
        guard !known.isEmpty else { return nil }
        return known.reduce(0, +)
    }

    /// Live content only: how far behind the live edge's wall clock the viewer is, in milliseconds:
    /// `now - programDate`, rounded. `programDate` is the item's `currentDate()`, which needs
    /// `EXT-X-PROGRAM-DATE-TIME` in the playlist. Returns nil (field omitted) when the date is
    /// unknown, the result is not finite, or it is negative (a date in the future).
    /// VOD content never reports a latency (`isLive` false -> nil).
    static func liveLatencyMilliseconds(isLive: Bool, now: Date, programDate: Date?) -> Int64? {
        guard isLive, let programDate else { return nil }
        let ms = (now.timeIntervalSince(programDate) * 1000).rounded()
        guard ms.isFinite, ms >= 0 else { return nil }
        return Int64(ms)
    }

    /// Removes the EPAS 0.8.0 QoS keys from an event's payload, and the payload itself when
    /// nothing is left, so an event for an older eventsink is exactly what it was before #72.
    static func strippingQoS(_ event: [String: Any]) -> [String: Any] {
        guard var payload = event["payload"] as? [String: Any],
              !keys.isDisjoint(with: payload.keys) else { return event }
        var event = event
        for key in keys { payload.removeValue(forKey: key) }
        event["payload"] = payload.isEmpty ? nil : payload
        return event
    }
}

/// A session's running dropped-frame total that never decreases. AVFoundation's access log
/// belongs to one `AVPlayerItem`; when the player moves to another item the new log starts
/// from zero, so the previous item's total is carried forward.
internal struct DroppedFramesTotal {
    private var currentItem: ObjectIdentifier?
    private var currentItemFrames = 0
    private var carried = 0
    private var hasValue = false

    /// Records the latest total for `item` and returns the session total, or nil when no item
    /// has reported a known value yet.
    mutating func update(item: ObjectIdentifier, itemFrames: Int?) -> Int? {
        if item != currentItem {
            carried += currentItemFrames
            currentItem = item
            currentItemFrames = 0
        }
        if let itemFrames {
            // An access log only grows; never let the reported total go down.
            currentItemFrames = max(currentItemFrames, itemFrames)
            hasValue = true
        }
        return hasValue ? carried + currentItemFrames : nil
    }
}
