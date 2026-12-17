//
//  AnalyticsEventSender.swift
//  VideoStreamTracker
//
//  Created by Kasper Blom on 2025-03-19.
//

import Foundation
import AVFoundation
import UIKit

internal enum SinkerEvent: CustomStringConvertible {
    case initEvent
    case loading
    case loaded
    case playing
    case heartbeat
    case error
    case stopped
    case seeking
    case seeked
    case buffering
    case buffered
    case bitrateChanged
    case warning
    case paused
    case metadata
    case report
    case audioTrackChanged
    case textTrackChanged

    /// Event names that only an EPAS 0.9.0+ eventsink accepts (#76).
    static let trackEventNames: Set<String> = [audioTrackChanged.description, textTrackChanged.description]

    var description: String {
        switch self {
        case .initEvent:
            return "init"
        case .loading:
            return "loading"
        case .loaded:
            return "loaded"
        case .playing:
            return "playing"
        case .heartbeat:
            return "heartbeat"
        case .error:
            return "error"
        case .stopped:
            return "stopped"
        case .seeking:
            return "seeking"
        case .seeked:
            return "seeked"
        case .buffering:
            return "buffering"
        case .buffered:
            return "buffered"
        case .bitrateChanged:
            return "bitrate_changed"
        case .warning:
            return "warning"
        case .paused:
            return "paused"
        case .metadata:
            return "metadata"
        case .report:
            return "report"
        case .audioTrackChanged:
            return "audio_track_changed"
        case .textTrackChanged:
            return "text_track_changed"
        }
    }
}

/// Why a session ended, sent as `stopped.payload.reason` (EPAS: "ended" | "error" | "aborted" | "unknown").
internal enum StopReason: String {
    case ended
    case error
    case aborted
    case unknown
}

/// The `AnalyticsEventSender` class is responsible for sending analytics events to the event sink if they are allowed by the state machine.
/// It also keeps track of the current session ID.
internal final class AnalyticsEventSender {
    private let sessionId = UUID().uuidString
    private let eventSink: EventLogging

    private let stateMachine = StateMachine()

    public var lastError: Error? = nil

    /// Obtain the machine hardware platform from the `uname()` unix command
    ///
    /// Example of return values
    ///  - `"iPhone8,1"` = iPhone 6s
    ///  - `"iPad6,7"` = iPad Pro (12.9-inch)
    static internal var unameMachine: String {
        var utsnameInstance = utsname()
        uname(&utsnameInstance)
        let optionalString: String? = withUnsafePointer(to: &utsnameInstance.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                ptr in String.init(validatingUTF8: ptr)
            }
        }
        return optionalString ?? "N/A"
    }

    /// The device's model identifier, e.g. `"iPhone16,1"`, `"iPad13,4"`, `"AppleTV14,1"`.
    /// On a simulator `uname()` returns the host CPU (`"arm64"`), so the simulated model is read
    /// from `SIMULATOR_MODEL_IDENTIFIER` instead.
    static internal var modelIdentifier: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        return unameMachine
    }

    /// Maps a model identifier to the EPAS `deviceType` class, using the same vocabulary as the
    /// Web SDK (`mobile`, `tablet`, `desktop`) plus `tv`. Returns `nil` when the class is unknown,
    /// so the field is omitted rather than guessed.
    static internal func deviceType(forModelIdentifier identifier: String) -> String? {
        if identifier.hasPrefix("AppleTV") { return "tv" }
        if identifier.hasPrefix("iPad") { return "tablet" }
        if identifier.hasPrefix("iPhone") || identifier.hasPrefix("iPod") { return "mobile" }
        if identifier.hasPrefix("Mac") { return "desktop" }  // iOS app running on Apple silicon Mac
        return nil
    }

    /// The platform the app runs on (#65): `tvOS` on Apple TV, `iPadOS` on an iPad,
    /// otherwise `iOS` (iPhone, iPod, or an iOS app on a Mac). Lets the dashboard split
    /// plays by platform as well as by device type.
    static internal func platform(forModelIdentifier identifier: String) -> String {
        if identifier.hasPrefix("AppleTV") { return "tvOS" }
        if identifier.hasPrefix("iPad") { return "iPadOS" }
        return "iOS"
    }

    /// `deviceType`, `deviceModel` and `platform` for the metadata payload.
    static internal var deviceFields: [String: Any] {
        let model = modelIdentifier
        var fields: [String: Any] = ["deviceModel": model]
        #if os(tvOS)
        fields["deviceType"] = "tv"
        fields["platform"] = "tvOS"
        #else
        if let type = deviceType(forModelIdentifier: model) {
            fields["deviceType"] = type
        }
        fields["platform"] = platform(forModelIdentifier: model)
        #endif
        return fields
    }

    /// A computed property to retrieve the current time in milliseconds.
    private var currentTimestamp: Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    init(logger eventSink: EventLogging) {
        self.eventSink = eventSink
    }

    private func sendEvent(eventType: SinkerEvent,
                   timestamp: Int64,
                   playhead: Int64,
                   duration: Int64,
                   payload: [String: Any]? = nil) {

        let toSend = stateMachine.events(for: eventType)
        if toSend.isEmpty {
            print("============Event \(eventType) not allowed in state \(stateMachine.currentState)")
        }
        for sendType in toSend {
            var event: [String: Any] = [
                "event": sendType.description,
                "sessionId": sessionId,
                "timestamp": timestamp,
                "playhead": playhead,
                "duration": duration
            ]

            if sendType == eventType, let payload {
                event["payload"] = payload
            }

            if let jsonData = try? JSONSerialization.data(withJSONObject: event, options: .prettyPrinted),
               let jsonString = String(data: jsonData, encoding: .utf8) {
                print("******* Sending JSON-event: \(jsonString)")
            } else {
                print("******* Sending event: \(event)")
            }

            sendToEventSink(event: event)
        }
    }

    func sendInitEvent(expectedStartTime: Int64) {
        sendEvent(eventType: .initEvent,
                  timestamp: currentTimestamp,
                  playhead: expectedStartTime,
                  duration: -1)
    }

    /// - Parameters:
    ///   - contentId, contentTitle: what is playing, as set by the app (#62); omitted when nil.
    ///   - timeZone: an IANA time zone to send instead of the device's own (#64).
    func sendMetadataEvent(isLive: Bool?, contentTitle: String?, contentId: String? = nil,
                           timeZone: String? = nil) {
        // Unknown values are omitted, not sent as null.
        var payload: [String: Any] = AnalyticsEventSender.deviceFields
        if let isLive { payload["live"] = isLive }
        if let contentTitle { payload["contentTitle"] = contentTitle }
        if let contentId { payload["contentId"] = contentId }
        // The device's IANA time zone, from which hosted Open Analytics derives the
        // country, as the Web SDK sends it (#64).
        payload["timeZone"] = timeZone ?? TimeZone.current.identifier
        sendEvent(eventType: .metadata,
                  timestamp: currentTimestamp,
                  playhead: 0,
                  duration: 0,
                  payload: payload)
    }

    /// - Parameters:
    ///   - droppedFrames: the session's dropped video frames so far; omitted when nil.
    ///   - liveLatencyMs: live content only, behind the live edge in ms; omitted when nil.
    ///   With neither, the heartbeat has no payload, as before #72. The eventsink logger drops
    ///   both for an eventsink below EPAS 0.8.0.
    func sendHeartbeatEvent(playhead: Int64, duration: Int64,
                            droppedFrames: Int? = nil, liveLatencyMs: Int64? = nil) {
        var payload: [String: Any] = [:]
        if let droppedFrames { payload["droppedFrames"] = droppedFrames }
        if let liveLatencyMs { payload["liveLatencyMs"] = liveLatencyMs }
        sendEvent(eventType: .heartbeat,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: payload.isEmpty ? nil : payload)
    }

    func sendLoadingEvent() {
        sendEvent(eventType: .loading,
                  timestamp: currentTimestamp,
                  playhead: 0,
                  duration: 0)
    }

    func sendLoadedEvent(playhead: Int64, duration: Int64) {
        sendEvent(eventType: .loaded,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration)
    }

    func sendPlayingEvent(playhead: Int64, duration: Int64) {
        sendEvent(eventType: .playing,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration)
    }

    func sendPausedEvent(playhead: Int64, duration: Int64) {
        sendEvent(eventType: .paused,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration)
    }

    func sendBufferingEvent(playhead: Int64, duration: Int64) {
        sendEvent(eventType: .buffering,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration)
    }

    func sendBufferedEvent(playhead: Int64, duration: Int64) {
        sendEvent(eventType: .buffered,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration)
    }

    func sendSeekingEvent(playhead: Int64, duration: Int64) {
        sendEvent(eventType: .seeking,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration)
    }

    func sendSeekedEvent(playhead: Int64, duration: Int64, payload: [String: Any]? = nil) {
        sendEvent(eventType: .seeked,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: payload)
    }

    func sendBitrateChangedEvent(playhead: Int64, duration: Int64, payload: [String: Any]? = nil) {
        sendEvent(eventType: .bitrateChanged,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: payload)
    }

    /// The eventsink logger drops both events for an eventsink below EPAS 0.9.0.
    func sendTrackChangedEvent(playhead: Int64, duration: Int64, selection: TrackSelection) {
        sendEvent(eventType: selection.kind == .audio ? .audioTrackChanged : .textTrackChanged,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: selection.payload)
    }

    func sendStoppedEvent(playhead: Int64, duration: Int64, reason: StopReason,
                          droppedFrames: Int? = nil) {
        // EPAS requires a string reason; a JSON null is rejected by the eventsink (#40).
        var payload: [String: Any] = ["reason": reason.rawValue]
        // EPAS 0.8.0 (#72): the session's dropped frames. No latency on stopped.
        if let droppedFrames { payload["droppedFrames"] = droppedFrames }
        sendEvent(eventType: .stopped,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: payload)
    }

    func sendErrorEvent(playhead: Int64, duration: Int64, issue: PlaybackIssue) {
        sendEvent(eventType: .error,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: issue.payload)
    }

    func sendWarningEvent(playhead: Int64, duration: Int64, issue: PlaybackIssue) {
        sendEvent(eventType: .warning,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: issue.payload)
    }

    func sendReportEvent(playhead: Int64,
                         duration: Int64,
                         payload: [String: Any]?=nil) {
        sendEvent(eventType: .report,
                  timestamp: currentTimestamp,
                  playhead: playhead,
                  duration: duration,
                  payload: payload)
    }

    private func sendToEventSink(event: [String: Any]) {

        eventSink.log(event)
    }
}
