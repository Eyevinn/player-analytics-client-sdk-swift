//
//  AvPlayerEventLogger.swift
//  VideoStreamTracker
//
//  Created by Kasper Blom on 2025-03-19.
//

import AVFoundation
import Foundation

public final class AVPlayerEventLogger: NSObject {

    // Internal enum to list events.
    enum PlayerEvent: CustomStringConvertible {
        case initEvent
        case loading
        case loaded
        case playing
        case paused
        case stopped(StopReason)
        case buffering
        case buffered
        case metadata
        case heartbeat
        case seeking(CMTime)
        case seeked(CMTime)
        case bitrateChanged(bitrate: Double, videoBitrate: Double, audioBitrate: Double)
        case errorOccurred(PlaybackIssue)
        case warning(PlaybackIssue)
        case trackChanged(TrackSelection)
        case report([String: Any]?)

        var description: String {
            switch self {
            case .initEvent:
                return "Init: Player ready for load."
            case .loading:
                return "Loading"
            case .loaded:
                return "Loaded"
            case .playing:
                return "Playing"
            case .paused:
                return "Paused"
            case .stopped(let reason):
                return "Stopped: \(reason.rawValue)"
            case .buffering:
                return "Buffering"
            case .buffered:
                return "Buffered"
            case .metadata:
                return "Metadata"
            case .heartbeat:
                return "Heartbeat"
            case .seeking(let time):
                return "Seeking initiated to: \(time.seconds) sec"
            case .seeked(let time):
                return "Seek completed at: \(time.seconds) sec"
            case .bitrateChanged(let bitrate, let videoBitrate, let audioBitrate):
                return "Bitrate Changed: \(bitrate) bps, video: \(videoBitrate) bps, audio: \(audioBitrate) bps (sent as Kbps)"
            case .errorOccurred(let issue):
                return "Error: \(issue.code) \(issue.message ?? "")"
            case .warning(let issue):
                return "Warning: \(issue.code) \(issue.message ?? "")"
            case .trackChanged(let selection):
                return "Track changed: \(selection.kind) \(selection.payload)"
            case .report(let payload):
                return "Report: \(payload)"
            }
        }
    }

    // MARK: - Properties

    private let player: AVPlayer
    private let analytics: AnalyticsEventSender

    // Observers & Notifications
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var playerStatusObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    private var accessLogObserver: NSObjectProtocol?
    private var errorLogObserver: NSObjectProtocol?

    // AVPlayerItemMetadataOutput to capture metadata events.
    private let metadataOutput = AVPlayerItemMetadataOutput()

    // Heartbeat Timer (fires, for example, every 5 seconds)
    /// Whether SGAI ad tracking is on for this session. Off unless enabled at init (#21).
    public let isSGAIAdTrackingEnabled: Bool

    /// Holds the per-ad SGAI tracking URLs (parsed from asset lists, or set by the app).
    let sgaiTrackingUrls = SGAIAdTrackingUrlsExtractor()

    /// Fires the SGAI ad events from AVPlayer's interstitials (#20); nil when SGAI
    /// tracking is off or the OS is older than iOS / tvOS 15.
    private(set) var sgaiAdTracking: SGAIAdTracking?

    /// While an ad break plays, the main content's state changes are not the viewer's
    /// experience (AVPlayer waits and jumps in time on the content), so they are not
    /// sent; the ad's own play / pause / wait is sent instead (#54).
    private var isInAdBreak: Bool { sgaiAdTracking?.isInAdBreak == true }
    /// An ad must wait this long before it counts as buffering, so the short wait
    /// between two ads in a break is not reported as a rebuffer.
    static let adBufferingDelay: TimeInterval = 1.0
    private var adBufferingWork: DispatchWorkItem?
    private var adBufferingSent = false
    /// A viewer pause during an ad was sent and not yet followed by `playing`.
    private var adPauseSent = false

    private var heartbeatTimer: Timer?
    /// The session's dropped-frame total across items (#72).
    private var droppedFramesTotal = DroppedFramesTotal()
    /// The last audio and subtitle selections, so only changes are sent (#76).
    private var trackSelections = TrackSelectionHistory()
    private let heartbeatInterval: TimeInterval = 30.0

    // Set once a `stopped` event has been sent, so a session never sends two.
    private var hasStopped = false

    // The session's metadata is sent once, when the item is ready to play.
    private var hasSentItemMetadata = false

    /// What is playing, as set by the app (#62); sent in every `metadata` event.
    private var contentId: String?
    private var contentTitle: String?
    /// An IANA time zone to send instead of the device's own (#64); nil = device time zone.
    private var timeZoneOverride: String?

    // Helper computed properties for analytics.
    private var currentPlayhead: Int64 {
        AVPlayerEventLogger.playheadMilliseconds(player.currentTime())
    }

    /// EPAS playhead in milliseconds, `-1` when unknown. Without a current item
    /// `currentTime()` is invalid and its seconds are NaN, which would trap in `Int64(_:)`.
    static func playheadMilliseconds(_ time: CMTime) -> Int64 {
        let seconds = time.seconds
        guard seconds.isFinite else { return -1 }
        return Int64(seconds * 1000)
    }

    private var totalDuration: Int64 {
        guard let duration = player.currentItem?.duration else { return -1 }
        // Spec `duration` for Live content is the live edge expressed as UTC wall-clock time in
        // milliseconds (VOD stays the finite stream length). For live, derive the live edge from
        // the item's `currentDate()`; when it is indeterminable, fall back to -1 (unknown).
        if isLiveContent {
            return AVPlayerEventLogger.liveEdgeUTCMilliseconds(from: player.currentItem?.currentDate())
        }
        return AVPlayerEventLogger.normalizeDuration(duration)
    }

    /// Converts a live-edge wall-clock `Date` into the UTC milliseconds value the spec expects for
    /// the `duration` field of Live content.
    ///
    /// Spec `duration` contract (Live): "live edge in UTC. -1 if unknown". This pure helper is
    /// kept free of any `AVPlayer` dependency so it can be unit-tested directly; the AVPlayer glue
    /// (`player.currentItem?.currentDate()`) stays thin in `totalDuration`.
    ///
    /// - Parameter date: The live-edge wall-clock date, or `nil` when it is indeterminable.
    /// - Returns: `Int64(date.timeIntervalSince1970 * 1000)` (UTC ms) for a determinable, finite
    ///   live edge; `-1` when `nil` or non-finite.
    static func liveEdgeUTCMilliseconds(from date: Date?) -> Int64 {
        guard let interval = date?.timeIntervalSince1970, interval.isFinite else { return -1 }
        return Int64(interval * 1000)
    }

    /// Normalizes an `AVPlayerItem` duration into the milliseconds value expected by the
    /// analytics spec.
    ///
    /// Spec `duration` contract: a finite length is reported in milliseconds, while an
    /// unknown/unavailable duration must be `-1` (never `0`, which is reserved for a genuine
    /// zero-length item). Live / indefinite items report `duration.seconds` as `NaN`, so the
    /// previous `duration > 0` guard incorrectly collapsed both "unknown" and "zero-length"
    /// into `0`.
    ///
    /// - Parameter cmTime: The item's duration `CMTime`.
    /// - Returns: `Int64(seconds * 1000)` for a finite, non-negative duration (0-length stays
    ///   `0`); `-1` for an indefinite, non-numeric, or `NaN` duration.
    static func normalizeDuration(_ cmTime: CMTime) -> Int64 {
        // Indefinite (live edge) or otherwise non-numeric (invalid / infinite) -> unknown.
        guard CMTIME_IS_NUMERIC(cmTime) else { return -1 }
        let seconds = cmTime.seconds
        // Guard against NaN / negative sentinels that survive the numeric check.
        guard seconds.isFinite, seconds >= 0 else { return -1 }
        return Int64(seconds * 1000)
    }

    /// Whether the current item should be reported as live in the metadata event.
    ///
    /// Derived from the current item's duration: a live stream reports an indefinite /
    /// non-numeric duration, whereas VOD reports a finite length. Falls back to `false`
    /// (VOD) when there is no current item.
    private var isLiveContent: Bool {
        guard let duration = player.currentItem?.duration else { return false }
        return AVPlayerEventLogger.isLiveStream(duration)
    }

    /// Determines whether a stream is live from its `AVPlayerItem` duration.
    ///
    /// Spec `metadata.payload.live` contract: `true` for live/dynamic content, `false` for
    /// VOD/static content. AVFoundation surfaces live/indefinite items with a duration that
    /// is either explicitly indefinite or otherwise non-numeric (invalid/infinite), and their
    /// `duration.seconds` evaluates to `NaN`. A VOD item exposes a finite, numeric duration.
    ///
    /// Kept pure and `CMTime`-based (no `AVPlayer` dependency) so it is unit-testable off-device,
    /// mirroring how #26 structured `normalizeDuration`.
    ///
    /// - Parameter cmDuration: The item's duration `CMTime`.
    /// - Returns: `true` when the duration is indefinite / non-numeric / `NaN` (live);
    ///   `false` for a finite, numeric duration (VOD).
    static func isLiveStream(_ cmDuration: CMTime) -> Bool {
        // Indefinite (live edge) or otherwise non-numeric (invalid / infinite) -> live.
        guard CMTIME_IS_NUMERIC(cmDuration) else { return true }
        // A numeric CMTime can still surface NaN/infinite seconds; treat those as live too.
        return !cmDuration.seconds.isFinite
    }

    /// The session's dropped video frames so far, from the current item's access log (#72).
    /// nil when there is no item, no access log, or AVFoundation reports every count as unknown.
    private var currentDroppedFrames: Int? {
        guard let item = player.currentItem else { return nil }
        let values = item.accessLog()?.events.map { $0.numberOfDroppedVideoFrames } ?? []
        return droppedFramesTotal.update(item: ObjectIdentifier(item),
                                         itemFrames: QoSMetrics.droppedFrames(fromAccessLogValues: values))
    }

    /// Live content only: how far behind the live edge's wall clock the viewer is (#72).
    private var currentLiveLatencyMs: Int64? {
        QoSMetrics.liveLatencyMilliseconds(isLive: isLiveContent, now: Date(),
                                           programDate: player.currentItem?.currentDate())
    }

    private var currentTimestamp: Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// Converts an AVFoundation bitrate (bits per second) to the Kbps integer EPAS expects
    /// for `bitrate_changed`. Unknown values (AVFoundation reports negative numbers or NaN)
    /// map to 0.
    static func kbps(fromBps bps: Double) -> Int {
        guard bps.isFinite, bps > 0 else { return 0 }
        return Int((bps / 1000).rounded())
    }

    // MARK: - Initialization

    /// Initialize the event logger with an AVPlayer and a logger.
    /// By instantiating this class, you will start tracking events from the AVPlayer
    /// - Parameters:
    ///   - player: The AVPlayer whose events will be tracked.
    ///   - eventSinkUrl: A URL to your Player Analytics Event sink
    ///   - enableSGAIAdTracking: Turn on SGAI (Server-Guided Ad Insertion) ad tracking.
    ///     Off by default, so existing integrations behave exactly as before. Mirrors the
    ///     Android SDK's `enableSGAIAdTracking(...)`. When on (iOS / tvOS 15 and later), the
    ///     SDK follows AVPlayer's HLS interstitials and calls the ad's tracking URLs for
    ///     podStart, impression, start, the quartiles, complete, pause, resume and podEnd.
    ///   - contentId: Your ID for what is playing, sent as `contentId` (#62). Optional.
    ///   - contentTitle: The title of what is playing, sent as `contentTitle`; the dashboard's
    ///     Content breakdown shows it (#62). Optional. Use ``setContent(id:title:)`` when the item changes.
    public convenience init(player: AVPlayer, eventSinkUrl url: URL, contentId: String? = nil,
                            contentTitle: String? = nil, enableSGAIAdTracking: Bool = false) {
        self.init(player: player, logger: EventSinkPlayerLogger(endpoint: url), contentId: contentId,
                  contentTitle: contentTitle, enableSGAIAdTracking: enableSGAIAdTracking)
    }

    /// Designated initializer; tests pass a capturing logger.
    init(player: AVPlayer, logger: EventLogging, contentId: String? = nil, contentTitle: String? = nil,
         enableSGAIAdTracking: Bool = false,
         sgaiPinger: SGAITrackingPinging = SGAIURLSessionPinger()) {
        self.player = player
        self.analytics = AnalyticsEventSender(logger: logger)
        self.isSGAIAdTrackingEnabled = enableSGAIAdTracking
        self.contentId = contentId
        self.contentTitle = contentTitle
        super.init()
        // Log init event as soon as logger is created and also loading since we usually don't get that.
        // Metadata waits until the item is ready to play, when live/VOD is known (#41).
        sendAnalytics(for: .initEvent)
        sendAnalytics(for: .loading)
        setupObservers()
        setupNotifications()
        setupMetadataTracking()
        if enableSGAIAdTracking { startSGAIAdTracking(pinger: sgaiPinger) }
    }

    private func startSGAIAdTracking(pinger: SGAITrackingPinging) {
        guard #available(iOS 15.0, tvOS 15.0, *) else { return }
        let tracker = SGAIAdEventTracker(
            lookup: { [weak self] key in self?.trackingUrls(forAd: key) },
            pinger: pinger)
        let adapter = SGAIInterstitialAdapter(player: player, store: sgaiTrackingUrls, tracker: tracker)
        adapter.onAdPlaybackChange = { [weak self] playback in self?.handleAdPlayback(playback) }
        adapter.onAdBreakEnd = { [weak self] in self?.handleAdBreakEnd() }
        sgaiAdTracking = adapter
    }

    /// The viewer's experience during an ad break, from the ad player (#54).
    func handleAdPlayback(_ playback: SGAIAdPlayback) {
        // Only changes are sent: the ad player reports `.playing` again at every ad in a
        // break, and the session was already playing.
        switch playback {
        case .paused:
            endAdBuffering()
            guard !adPauseSent else { return }
            adPauseSent = true
            sendAnalytics(for: .paused)
        case .playing:
            cancelAdBufferingTimer()
            guard adPauseSent || adBufferingSent else { return }
            endAdBuffering()
            adPauseSent = false
            startHeartbeatTimer()
            sendAnalytics(for: .playing)
        case .waiting:
            guard adBufferingWork == nil, !adBufferingSent else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.adBufferingWork = nil
                guard self.isInAdBreak else { return }
                self.adBufferingSent = true
                self.sendAnalytics(for: .buffering)
            }
            adBufferingWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.adBufferingDelay, execute: work)
        }
    }

    private func cancelAdBufferingTimer() {
        adBufferingWork?.cancel()
        adBufferingWork = nil
    }

    /// After a break, bring the session back in line with the content: the content's own
    /// state change at the break's end may have arrived while the break still counted.
    private func handleAdBreakEnd() {
        endAdBuffering()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isInAdBreak else { return }
            switch self.player.timeControlStatus {
            case .playing where self.adPauseSent:
                self.adPauseSent = false
                self.startHeartbeatTimer()
                self.sendAnalytics(for: .playing)
            case .paused where !self.adPauseSent:
                self.adPauseSent = false
                self.sendAnalytics(for: .paused)
            default:
                self.adPauseSent = false
            }
            self.reportTrackSelections()
        }
    }

    /// Close a buffering period that started during an ad.
    private func endAdBuffering() {
        cancelAdBufferingTimer()
        guard adBufferingSent else { return }
        adBufferingSent = false
        sendAnalytics(for: .buffered)
    }

    deinit {
        // Tearing down the logger before the item ended counts as the viewer leaving.
        sendAnalytics(for: .stopped(.aborted))
        removeObservers()
        sgaiAdTracking?.invalidate()
    }

    // MARK: - Public API

    /// Ends the tracked session. Call this when playback is stopped or torn down before the
    /// item has played to the end; sends `stopped` with reason "aborted" unless the session
    /// has already ended. Releasing the logger has the same effect.
    public func stopTracking() {
        stopHeartbeatTimer()
        sgaiAdTracking?.invalidate()
        sendAnalytics(for: .stopped(.aborted))
    }

    /// Sends your own `report` event. It no longer also sends a `metadata` event whose title is
    /// "Report: ...": that overwrote the content title the dashboard shows (#62).
    public func report(payload: [String: Any]?) {
        sendAnalytics(for: .report(payload))
    }

    /// Sets what is playing (#62), for example when the player moves to a new item. The values go
    /// into every `metadata` event from now on; if the session's metadata was already sent, a new
    /// `metadata` event is sent at once. Pass nil to stop sending a field.
    public func setContent(id: String?, title: String?) {
        contentId = id
        contentTitle = title
        if hasSentItemMetadata { sendAnalytics(for: .metadata) }
    }

    /// Sends this IANA time zone (e.g. "Europe/Stockholm") instead of the device's own, from the
    /// next `metadata` event on (#64). Pass nil to go back to the device time zone.
    public func setTimeZone(_ identifier: String?) {
        timeZoneOverride = identifier
    }

    // MARK: - SGAI ad tracking URLs

    /// Sets the tracking URLs for one ad, replacing any URLs stored for that ad
    /// (for example ones parsed from the asset list). Mirrors the Android SDK's
    /// `setAdTrackingUrls(adKey, trackingMap)`.
    ///
    /// - Parameters:
    ///   - trackingMap: URLs per ad event, keyed by the event name used in SGAI asset lists:
    ///     `impression`, `start`, `firstQuartile`, `midpoint`, `thirdQuartile`, `complete`,
    ///     `pause`, `resume`, `podStart`, `podEnd`. Events with no URLs are dropped; an empty
    ///     map removes the ad's URLs.
    ///   - adKey: The ad's key: `pod_<adBreakId>` for an ad break, or `<adsId>_0_<index>` for
    ///     an ad within it, the same keys the Android SDK uses (e.g. `ad-session-1_0_0`).
    public func setAdTrackingUrls(_ trackingMap: [String: [String]], forAd adKey: String) {
        sgaiTrackingUrls.setTrackingUrls(trackingMap, forAd: adKey)
    }

    /// The tracking URLs stored for one ad, keyed by event name, or `nil` if there are none.
    /// Mirrors the Android SDK's `getTrackingUrlsForAd(adKey)`.
    public func trackingUrls(forAd adKey: String) -> [String: [String]]? {
        sgaiTrackingUrls.trackingUrls(forAd: adKey)?.urlsByEvent
    }
    // MARK: - Setup Observers

    private func setupObservers() {
        // Observe the currentItem's status to determine when it is ready.
        playerStatusObservation = player.observe(\.currentItem?.status, options: [.new, .old]) {
            [weak self] player, _ in
            guard let self = self else { return }
            switch player.currentItem?.status {
            case .unknown:
                sendAnalytics(for: .loading)
            case .readyToPlay:
                sendAnalytics(for: .loaded)
                if !self.hasSentItemMetadata {
                    self.hasSentItemMetadata = true
                    sendAnalytics(for: .metadata)
                }
                self.reportTrackSelections()
            case .failed:
                self.endSession(withFatal: player.currentItem?.error)
            default:
                break
            }
        }

        // Observe timeControlStatus (playing, paused, buffering).
        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new, .old]) {
            [weak self] player, _ in
            guard let self = self else { return }
            if self.isInAdBreak { return }
            switch player.timeControlStatus {
            case .playing:
                self.cancelPendingBuffering()
                self.startHeartbeatTimer()
                sendAnalytics(for: .playing)
            case .paused:
                self.cancelPendingBuffering()
                sendAnalytics(for: .paused)
            case .waitingToPlayAtSpecifiedRate:
                self.handleWaiting(item: player.currentItem)
            @unknown default:
                break
            }
        }

        // Observe buffering status.
        if let item = player.currentItem {
            bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) {
                [weak self] item, change in
                if let isEmpty = change.newValue, isEmpty, self?.isInAdBreak != true {
                    self?.sendAnalytics(for: .buffering)
                }
            }

            keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) {
                [weak self] item, change in
                if let likelyToKeepUp = change.newValue, likelyToKeepUp, self?.isInAdBreak != true {
                    self?.sendAnalytics(for: .buffered)
                }
            }
        }
    }

    /// AVPlayer waits briefly (about 20 ms, buffer full) every time playback resumes, and
    /// reports it as `.waitingToPlayAtSpecifiedRate`. That is not buffering. Report
    /// `buffering` only when playback is waiting for data: the buffer is empty or not likely
    /// to keep up, or the wait lasts longer than `bufferingGracePeriod` (#59).
    static let bufferingGracePeriod: TimeInterval = 1.0
    private var pendingBuffering: DispatchWorkItem?

    private func handleWaiting(item: AVPlayerItem?) {
        let waitingForData = item.map { $0.isPlaybackBufferEmpty || !$0.isPlaybackLikelyToKeepUp } ?? true
        if waitingForData {
            cancelPendingBuffering()
            sendAnalytics(for: .buffering)
            return
        }
        guard pendingBuffering == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingBuffering = nil
            if self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                self.sendAnalytics(for: .buffering)
            }
        }
        pendingBuffering = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bufferingGracePeriod, execute: work)
    }

    private func cancelPendingBuffering() {
        pendingBuffering?.cancel()
        pendingBuffering = nil
    }

    // MARK: - Setup Notifications

    private func setupNotifications() {
        // Playback ended.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playbackDidEnd(notification:)),
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem)

        // Logs from the player item access log.
        accessLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newAccessLogEntryNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            self?.processAccessLog()
        }

        // Logs from the player item error log.
        errorLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            self?.processErrorLog()
        }

        // Playback that started but can't go on. The item's status can stay `readyToPlay`.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playbackFailedToEnd(_:)),
            name: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: player.currentItem)

        // The audio or subtitle selection changed. Observed for every item, so it also works
        // after the player moves to another one.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mediaSelectionDidChange(_:)),
            name: AVPlayerItem.mediaSelectionDidChangeNotification,
            object: nil)

        // Observe time jumps.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(timeJumped(_:)),
            name: AVPlayerItem.timeJumpedNotification,
            object: player.currentItem)
    }

    // MARK: - Metadata Tracking

    private func setupMetadataTracking() {
        guard let item = player.currentItem else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.metadataOutput.setDelegate(self, queue: .main)
            if !item.outputs.contains(self.metadataOutput) {
                item.add(self.metadataOutput)
            }
        }
    }

    // MARK: - Heartbeat Implementation

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: heartbeatInterval, repeats: true) {
            [weak self] _ in
            self?.sendAnalytics(for: .heartbeat)
        }
    }

    private func stopHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    // MARK: - Logging Helpers

    /// Maps PlayerEvent values to AnalyticsEventSender calls for conformity with other platforms.
    private func sendAnalytics(for event: PlayerEvent) {
        switch event {
        case .initEvent:
            // For init events, we use expected start time = 0.
            analytics.sendInitEvent(expectedStartTime: 0)

        case .loading:
            analytics.sendLoadingEvent()

        case .loaded:
            analytics.sendLoadedEvent(
                playhead: currentPlayhead,
                duration: totalDuration)

        case .playing:
            analytics.sendPlayingEvent(
                playhead: currentPlayhead,
                duration: totalDuration)

        case .paused:
            analytics.sendPausedEvent(
                playhead: currentPlayhead,
                duration: totalDuration)

        case .stopped(let reason):
            guard !hasStopped else { return }
            hasStopped = true
            analytics.sendStoppedEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                reason: reason,
                droppedFrames: currentDroppedFrames)

        case .buffering:
            analytics.sendBufferingEvent(
                playhead: currentPlayhead,
                duration: totalDuration)

        case .buffered:
            analytics.sendBufferedEvent(
                playhead: currentPlayhead,
                duration: totalDuration)

        case .metadata:
            // Derive live/VOD from the current item. The session's metadata is sent once the
            // item is ready to play, when its duration (and so live/VOD) is known; before
            // that an indefinite duration would read as live (#41). Without an item `live` is
            // omitted rather than guessed.
            analytics.sendMetadataEvent(
                isLive: player.currentItem == nil ? nil : isLiveContent,
                contentTitle: contentTitle,
                contentId: contentId,
                timeZone: timeZoneOverride)

        case .heartbeat:
            analytics.sendHeartbeatEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                droppedFrames: currentDroppedFrames,
                liveLatencyMs: currentLiveLatencyMs)

        case .seeking(let time):
            let seekPlayhead = Int64(time.seconds * 1000)
            analytics.sendSeekingEvent(
                playhead: seekPlayhead,
                duration: totalDuration)

        case .seeked(let time):
            let payload: [String: Any] = ["seekedTime": time.seconds]
            analytics.sendSeekedEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                payload: payload)

        case .bitrateChanged(let bitrate, let videoBitrate, let audioBitrate):
            // AVFoundation reports bits per second; EPAS `bitrate_changed` is in Kbps.
            let payload: [String: Any] = [
                "bitrate": AVPlayerEventLogger.kbps(fromBps: bitrate),
                "videoBitrate": AVPlayerEventLogger.kbps(fromBps: videoBitrate),
                "audioBitrate": AVPlayerEventLogger.kbps(fromBps: audioBitrate)
            ]
            analytics.sendBitrateChangedEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                payload: payload)

        case .errorOccurred(let issue):
            analytics.sendErrorEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                issue: issue)

        case .warning(let issue):
            analytics.sendWarningEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                issue: issue)

        case .trackChanged(let selection):
            analytics.sendTrackChangedEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                selection: selection)

        case .report(let payload):
            let sendPayload = payload
            analytics.sendReportEvent(
                playhead: currentPlayhead,
                duration: totalDuration,
                payload: sendPayload)

        }
    }

    // MARK: - Notification Handlers

    @objc private func playbackDidEnd(notification: Notification) {
        stopHeartbeatTimer()
        sendAnalytics(for: .stopped(.ended))
    }

    @objc private func timeJumped(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem, !isInAdBreak else { return }
        let currentTime = item.currentTime()
        sendAnalytics(for: .seeked(currentTime))
    }

    @objc private func mediaSelectionDidChange(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem, item === player.currentItem else { return }
        reportTrackSelections()
    }

    /// Sends the current audio and subtitle selection, if it is not the last one sent (#76).
    /// The groups are loaded first: reading them before that would block the caller.
    private func reportTrackSelections() {
        guard let item = player.currentItem else { return }
        let key = "availableMediaCharacteristicsWithMediaSelectionOptions"
        item.asset.loadValuesAsynchronously(forKeys: [key]) { [weak self, weak item] in
            DispatchQueue.main.async {
                // An ad break is not the viewer choosing a track; the selection is read again after it.
                guard let self, let item, item === self.player.currentItem, !self.isInAdBreak,
                      item.asset.statusOfValue(forKey: key, error: nil) == .loaded else { return }
                // Without an audible group the stream has one audio track and no information
                // about it, so there is nothing to report. Without a legible group there are
                // no subtitles, which is reported as off.
                if let audible = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible) {
                    self.reportTrack(.selected(item.currentMediaSelection.selectedMediaOption(in: audible), kind: .audio))
                }
                let legible = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
                self.reportTrack(.selected(legible.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) },
                                           kind: .text))
            }
        }
    }

    private func reportTrack(_ selection: TrackSelection) {
        guard trackSelections.isChange(selection) else { return }
        sendAnalytics(for: .trackChanged(selection))
    }

    private func processAccessLog() {
        guard let accessLog = player.currentItem?.accessLog(),
            let lastEvent = accessLog.events.last
        else { return }

        print("###########################")
        print ("Access log: \(accessLog)")
        print("###########################")
        let avgAudioBitrate = lastEvent.averageAudioBitrate

        #if os(watchOS)
            let avgVideoBitrate = 0
        #else
            let avgVideoBitrate = lastEvent.averageVideoBitrate
        #endif
        sendAnalytics(for: .bitrateChanged(bitrate: lastEvent.indicatedBitrate, videoBitrate: avgVideoBitrate, audioBitrate: avgAudioBitrate))
    }

    /// An error log entry is not fatal: AVPlayer logs it and tries to play on (#74).
    private func processErrorLog() {
        guard let entry = player.currentItem?.errorLog()?.events.last else { return }
        sendAnalytics(for: .warning(.errorLogEntry(
            domain: entry.errorDomain,
            statusCode: entry.errorStatusCode,
            comment: entry.errorComment)))
    }

    @objc private func playbackFailedToEnd(_ notification: Notification) {
        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        endSession(withFatal: error ?? player.currentItem?.error)
    }

    /// Sends the fatal error, then ends the session (EPAS: the `stopped` after an `error` SHOULD
    /// carry reason "error"). A second call does nothing: no event follows `stopped`.
    private func endSession(withFatal error: Error?) {
        stopHeartbeatTimer()
        sendAnalytics(for: .errorOccurred(.fatal(error)))
        sendAnalytics(for: .stopped(.error))
    }

    /// Seek operation that logs before and after the seek.
    public func seek(to time: CMTime, completion: ((Bool) -> Void)? = nil) {
        sendAnalytics(for: .seeking(time))
        player.seek(to: time) { [weak self] finished in
            guard let self else { completion?(finished); return }
            self.sendAnalytics(for: .seeked(time))
            // EPAS: a seek ends in `playing` when playback goes on. AVPlayer stays
            // `.playing` through a seek, so no status change would send it (#56).
            if self.player.timeControlStatus == .playing {
                self.sendAnalytics(for: .playing)
            }
            completion?(finished)
        }
    }

    // MARK: - Remove Observers

    private func removeObservers() {
        timeControlStatusObservation?.invalidate()
        playerStatusObservation?.invalidate()
        bufferEmptyObservation?.invalidate()
        keepUpObservation?.invalidate()
        heartbeatTimer?.invalidate()

        if let obs = accessLogObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = errorLogObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        NotificationCenter.default.removeObserver(self)
    }
}

// MARK: - AVPlayerItemMetadataOutputPushDelegate

extension AVPlayerEventLogger: @preconcurrency AVPlayerItemMetadataOutputPushDelegate {

    @MainActor
    public func metadataOutput(
        _ output: AVPlayerItemMetadataOutput,
        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
        from track: AVPlayerItemTrack?
    ) {
        // Timed metadata from the stream (ID3 and similar) used to be sent as a `metadata`
        // event with the tag's value as `contentTitle`, which overwrote the title set by the
        // app and the dashboard's Content breakdown (#62). It is no longer sent; the session's
        // metadata comes from `setContent(id:title:)` and the device fields.
        _ = groups
    }
}

extension AVPlayerEventLogger: @unchecked Sendable {}
