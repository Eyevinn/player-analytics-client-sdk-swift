//
//  TrackSelectionTests.swift
//  VideoStreamTrackerTests
//
//  `audio_track_changed` and `text_track_changed` (EPAS 0.9.0, #76). The end-to-end test is
//  skipped unless `TEST_RUNNER_TRACKS_E2E_URL` is set to an HLS stream with Swedish (default)
//  and English audio, and Swedish, English SDH and forced English subtitles, none on by default.
//

import AVFoundation
import XCTest
@testable import VideoStreamTracker

final class TrackSelectionTests: XCTestCase {

    private func json(_ payload: [String: Any]) -> NSDictionary { payload as NSDictionary }

    func testNothingSelectedIsOnlyEnabledFalse() {
        XCTAssertEqual(json(TrackSelection.selected(nil, kind: .text).payload), ["enabled": false])
        XCTAssertEqual(json(TrackSelection.selected(nil, kind: .audio).payload), ["enabled": false])
    }

    func testAudioPayload() {
        let audio = TrackSelection(kind: .audio, enabled: true, language: "sv", label: "Svenska")
        XCTAssertEqual(json(audio.payload), ["enabled": true, "language": "sv", "label": "Svenska"])
    }

    func testTextPayload() {
        var text = TrackSelection(kind: .text, enabled: true, language: "en", label: "English")
        XCTAssertEqual(json(text.payload),
                       ["enabled": true, "language": "en", "label": "English", "kind": "subtitles"])
        text.isForced = true
        XCTAssertEqual(text.payload["forced"] as? Bool, true)
        text.isCaptions = true
        XCTAssertEqual(text.payload["kind"] as? String, "captions")
    }

    func testUnknownFieldsAreLeftOut() {
        for language in [nil, "", "und"] {
            let audio = TrackSelection(kind: .audio, enabled: true, language: language, label: "")
            XCTAssertEqual(json(audio.payload), ["enabled": true])
        }
    }

    func testOnlyChangesPerKindAreReported() {
        var history = TrackSelectionHistory()
        let swedish = TrackSelection(kind: .audio, enabled: true, language: "sv", label: "Svenska")
        XCTAssertTrue(history.isChange(swedish))
        XCTAssertFalse(history.isChange(swedish))
        XCTAssertTrue(history.isChange(.off(.text)), "the first text selection, even off")
        XCTAssertFalse(history.isChange(.off(.text)))
        XCTAssertFalse(history.isChange(swedish), "text does not reset audio")
        XCTAssertTrue(history.isChange(.off(.audio)))
    }

    func testTrackEventsOnlyReachAnEventsinkThatAcceptsThem() {
        let names = ["init", "loaded", "audio_track_changed", "text_track_changed", "playing"]
        let answers: [(version: String?, tracks: Bool)] =
            [(nil, false), ("0.7.0", false), ("0.8.2", false), ("0.9.0", true), ("0.10.0", true), ("1.0.0", true)]
        for (version, tracks) in answers {
            var body: [String: Any] = ["sessionId": "s1", "heartbeatInterval": 5000]
            body["epasVersion"] = version
            HandshakeStubProtocol.reset(initBody: body)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [HandshakeStubProtocol.self]
            let logger = EventSinkPlayerLogger(endpoint: URL(string: "https://sink.test/")!,
                                               session: URLSession(configuration: config))
            for name in names { logger.log(["event": name, "payload": ["enabled": false]]) }
            let deadline = Date().addingTimeInterval(5)
            while HandshakeStubProtocol.recorded.last?["event"] as? String != "playing" && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            let sent = HandshakeStubProtocol.recorded.compactMap { $0["event"] as? String }
            XCTAssertEqual(sent, tracks ? names : ["init", "loaded", "playing"], version ?? "no version")
        }
    }

    // MARK: - End to end

    func testSelectionAndSwitchesAreReportedOnce() throws {
        guard let string = ProcessInfo.processInfo.environment["TRACKS_E2E_URL"], let url = URL(string: string) else {
            throw XCTSkip("Set TRACKS_E2E_URL to run this test")
        }
        let capture = CapturingLogger()
        let player = AVPlayer(url: url)
        player.isMuted = true
        let logger = AVPlayerEventLogger(player: player, logger: capture)
        player.play()
        wait(4)
        let item = try XCTUnwrap(player.currentItem)
        let audio = try XCTUnwrap(item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible))
        let text = try XCTUnwrap(item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible))
        for option in audio.options + text.options {
            print("TRACKS option: \(option.mediaType.rawValue) \(TrackSelection.selected(option, kind: option.mediaType == .audio ? .audio : .text).payload)")
        }
        print("TRACKS initial: \(tracks(capture))")
        let initial = tracks(capture).count

        let english = try XCTUnwrap(audio.options.first { $0.extendedLanguageTag == "en" })
        let swedish = try XCTUnwrap(text.options.first { $0.extendedLanguageTag == "sv" })
        let sdh = try XCTUnwrap(text.options.first { $0.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) })
        item.select(english, in: audio); wait(2)
        item.select(english, in: audio); wait(1)
        item.select(swedish, in: text); wait(2)
        item.select(sdh, in: text); wait(2)
        item.select(nil, in: text); wait(2)

        let sent = tracks(capture)
        print("TRACKS all: \(sent)")
        XCTAssertEqual(initial, 2, "one audio and one text event at the start")
        XCTAssertEqual(sent.first?.0, "audio_track_changed")
        XCTAssertEqual(sent.first?.1["language"] as? String, "sv")
        let changes = sent.dropFirst(initial).map { ($0.0, $0.1["language"] as? String, $0.1["kind"] as? String, $0.1["enabled"] as? Bool) }
        XCTAssertEqual(changes.count, 5, "\(changes)")
        guard changes.count == 5 else { return }
        XCTAssertTrue(changes[0] == ("audio_track_changed", "en", nil, true), "\(changes)")
        // AVPlayer turns on the forced English subtitles together with the English audio.
        XCTAssertTrue(changes[1] == ("text_track_changed", "en", "subtitles", true), "\(changes)")
        XCTAssertEqual(sent[initial + 1].1["forced"] as? Bool, true)
        XCTAssertTrue(changes[2] == ("text_track_changed", "sv", "subtitles", true), "\(changes)")
        XCTAssertTrue(changes[3] == ("text_track_changed", "en", "captions", true), "\(changes)")
        XCTAssertTrue(changes[4] == ("text_track_changed", nil, nil, false), "\(changes)")
        withExtendedLifetime(logger) {}
    }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func tracks(_ capture: CapturingLogger) -> [(String, [String: Any])] {
        capture.events.compactMap { event in
            guard let name = event["event"] as? String, SinkerEvent.trackEventNames.contains(name) else { return nil }
            return (name, event["payload"] as? [String: Any] ?? [:])
        }
    }
}
