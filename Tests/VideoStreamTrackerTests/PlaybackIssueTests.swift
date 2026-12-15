//
//  PlaybackIssueTests.swift
//  VideoStreamTrackerTests
//
//  Recoverable error log entries are warnings, fatal failures are errors, and both carry a
//  code (#74). The end-to-end tests are skipped unless the URLs are set (see
//  PlaybackEndToEndTests): `TEST_RUNNER_MISSING_SEGMENT_E2E_URL` (a stream with one segment that
//  answers 404), `TEST_RUNNER_MANIFEST_404_E2E_URL`, `TEST_RUNNER_BREAKS_MIDWAY_E2E_URL` (a server
//  that closes the connection on later segments).
//

import AVFoundation
import XCTest
@testable import VideoStreamTracker

final class PlaybackIssueTests: XCTestCase {

    func testErrorLogEntryMapsToDomainAndStatus() {
        let issue = PlaybackIssue.errorLogEntry(domain: "CoreMediaErrorDomain", statusCode: -12938,
                                                comment: "HTTP 404: File Not Found")
        XCTAssertEqual(issue.payload as? [String: String], [
            "category": "AVPlayerItemErrorLog",
            "code": "CoreMediaErrorDomain:-12938",
            "message": "HTTP 404: File Not Found",
        ])
    }

    func testFatalErrorMapsToDomainAndCode() {
        let error = NSError(domain: NSURLErrorDomain, code: -1100,
                            userInfo: [NSLocalizedDescriptionKey: "Not found"])
        XCTAssertEqual(PlaybackIssue.fatal(error).payload as? [String: String], [
            "category": "AVPlayerError", "code": "NSURLErrorDomain:-1100", "message": "Not found",
        ])
    }

    func testCodeIsNeverMissingAndMessageIsNeverNull() {
        let issues = [
            PlaybackIssue.fatal(nil),
            .errorLogEntry(domain: nil, statusCode: nil, comment: nil),
            .errorLogEntry(domain: "", statusCode: nil, comment: ""),
        ]
        for issue in issues {
            XCTAssertEqual(issue.payload["code"] as? String, "unknown")
            XCTAssertNil(issue.payload["message"])
        }
        XCTAssertEqual(PlaybackIssue.errorLogEntry(domain: nil, statusCode: 404, comment: nil).code, "404")
    }

    func testAWarningDoesNotMuteTheSession() {
        let capture = CapturingLogger()
        let sender = startedSender(capture)
        sender.sendWarningEvent(playhead: 1, duration: 10_000,
                                issue: .errorLogEntry(domain: "CoreMediaErrorDomain", statusCode: -12938, comment: nil))
        sender.sendHeartbeatEvent(playhead: 2, duration: 10_000)
        XCTAssertEqual(names(capture).suffix(2), ["warning", "heartbeat"])
    }

    func testAFatalErrorEndsTheSessionOnce() {
        let capture = CapturingLogger()
        let sender = startedSender(capture)
        for _ in 0..<2 {
            sender.sendErrorEvent(playhead: 1, duration: 10_000, issue: .fatal(nil))
            sender.sendStoppedEvent(playhead: 1, duration: 10_000, reason: .error)
        }
        XCTAssertEqual(names(capture).suffix(3), ["playing", "error", "stopped"])
    }

    // MARK: - End to end

    func testAMissingSegmentIsAWarningAndHeartbeatsGoOn() throws {
        let (events, capture) = try play("MISSING_SEGMENT_E2E_URL", seconds: 45)
        let warning = try XCTUnwrap(events.firstIndex(of: "warning"), "\(events)")
        XCTAssertFalse(events.contains("error"), "\(events)")
        XCTAssertTrue(events[warning...].contains("heartbeat"), "\(events)")
        assertIssuesHaveCodes(capture)
    }

    func testAMissingManifestIsAnErrorThenStopped() throws {
        let (events, capture) = try play("MANIFEST_404_E2E_URL", seconds: 8)
        XCTAssertEqual(events.filter { $0 == "error" }.count, 1, "\(events)")
        XCTAssertEqual(events.suffix(2), ["error", "stopped"], "\(events)")
        let stopped = capture.events(named: "stopped").last?["payload"] as? [String: Any]
        XCTAssertEqual(stopped?["reason"] as? String, "error")
        assertIssuesHaveCodes(capture)
    }

    /// The connection drops for every segment after the first few, so playback starts and then
    /// can't go on. The retries are warnings, but the view must still end as a failure. (With 404s
    /// instead, AVPlayer drops the missing segments from a VOD and plays to a shorter end.)
    func testPlaybackThatCannotGoOnIsAnError() throws {
        let (events, capture) = try play("BREAKS_MIDWAY_E2E_URL", seconds: 60)
        XCTAssertTrue(events.contains("playing"), "\(events)")
        XCTAssertEqual(events.suffix(2), ["error", "stopped"], "\(events)")
        XCTAssertEqual(events.filter { $0 == "error" }.count, 1, "\(events)")
        assertIssuesHaveCodes(capture)
    }

    // MARK: - Helpers

    private func startedSender(_ capture: CapturingLogger) -> AnalyticsEventSender {
        let sender = AnalyticsEventSender(logger: capture)
        sender.sendInitEvent(expectedStartTime: 0)
        sender.sendLoadingEvent()
        sender.sendLoadedEvent(playhead: 0, duration: 10_000)
        sender.sendPlayingEvent(playhead: 0, duration: 10_000)
        return sender
    }

    private func names(_ capture: CapturingLogger) -> [String] {
        capture.events.compactMap { $0["event"] as? String }
    }

    private func play(_ variable: String, seconds: TimeInterval) throws -> ([String], CapturingLogger) {
        guard let string = ProcessInfo.processInfo.environment[variable], let url = URL(string: string) else {
            throw XCTSkip("Set \(variable) to a local stream to run this test")
        }
        let capture = CapturingLogger()
        let player = AVPlayer(url: url)
        player.isMuted = true
        let logger = AVPlayerEventLogger(player: player, logger: capture)
        player.play()
        let done = expectation(description: "play")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 5)
        let events = names(capture)
        print("\(variable) events: \(events)")
        for event in capture.events where ["error", "warning"].contains(event["event"] as? String) {
            print("\(variable) issue: \(event)")
        }
        withExtendedLifetime(logger) {}
        return (events, capture)
    }

    private func assertIssuesHaveCodes(_ capture: CapturingLogger) {
        for event in capture.events(named: "error") + capture.events(named: "warning") {
            let code = (event["payload"] as? [String: Any])?["code"] as? String
            XCTAssertFalse(code?.isEmpty ?? true, "\(event)")
        }
    }
}
