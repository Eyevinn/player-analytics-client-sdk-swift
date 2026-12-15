//
//  QoSFieldTests.swift
//  VideoStreamTrackerTests
//
//  Dropped frames and live latency on heartbeat and stopped, gated on EPAS 0.8.0 (#72).
//

import XCTest
@testable import VideoStreamTracker

final class QoSFieldTests: XCTestCase {

    // MARK: - Gate: what reaches the eventsink

    /// Logs init, then a heartbeat and a stopped carrying QoS fields; returns the bodies sent.
    private func session(initBody: [String: Any]) -> [[String: Any]] {
        HandshakeStubProtocol.reset(initBody: initBody)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HandshakeStubProtocol.self]
        let logger = EventSinkPlayerLogger(endpoint: URL(string: "https://sink.test/")!, session: URLSession(configuration: config))
        logger.log(["event": "init", "sessionId": "s1", "playhead": 0, "duration": -1])
        logger.log(["event": "heartbeat", "sessionId": "s1", "playhead": 30000, "duration": -1,
                    "payload": ["droppedFrames": 7, "liveLatencyMs": 8200]])
        logger.log(["event": "stopped", "sessionId": "s1", "playhead": 40000, "duration": -1,
                    "payload": ["reason": "ended", "droppedFrames": 7]])
        let deadline = Date().addingTimeInterval(5)
        while HandshakeStubProtocol.recorded.count < 3 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return HandshakeStubProtocol.recorded
    }

    func testOlderOrSilentEventsinkGetsHeartbeatAndStoppedAsBefore() {
        let answers: [[String: Any]] = [
            ["sessionId": "s1", "heartbeatInterval": 5000, "epasVersion": "0.7.0"],
            ["sessionId": "s1", "heartbeatInterval": 5000],
            ["sessionId": "s1", "heartbeatInterval": 5000, "epasVersion": "n/a"],
        ]
        for answer in answers {
            let bodies = session(initBody: answer)
            XCTAssertEqual(bodies.count, 3, "\(answer)")
            let heartbeat = bodies.first { $0["event"] as? String == "heartbeat" }
            let stopped = bodies.first { $0["event"] as? String == "stopped" }
            XCTAssertNotNil(heartbeat, "\(answer)")
            XCTAssertNil(heartbeat?["payload"], "heartbeat has no payload: \(answer)")
            XCTAssertEqual(stopped?["payload"] as? [String: String], ["reason": "ended"], "\(answer)")
        }
    }

    func testEpas080EventsinkGetsTheQoSFields() {
        for version in ["0.8.0", "0.8.2", "0.10.0"] {
            let bodies = session(initBody: ["sessionId": "s1", "heartbeatInterval": 5000, "epasVersion": version])
            let heartbeat = bodies.first { $0["event"] as? String == "heartbeat" }
            let stopped = bodies.first { $0["event"] as? String == "stopped" }
            let hb = heartbeat?["payload"] as? [String: Int]
            XCTAssertEqual(hb, ["droppedFrames": 7, "liveLatencyMs": 8200], version)
            let st = stopped?["payload"] as? [String: Any]
            XCTAssertEqual(st?["reason"] as? String, "ended", version)
            XCTAssertEqual(st?["droppedFrames"] as? Int, 7, version)
        }
    }

    func testStrippingKeepsOtherPayloadKeys() {
        let event: [String: Any] = ["event": "stopped", "payload": ["reason": "error", "droppedFrames": 3, "totalFrames": 900]]
        let stripped = QoSMetrics.strippingQoS(event)
        XCTAssertEqual(stripped["payload"] as? [String: String], ["reason": "error"])
        let other: [String: Any] = ["event": "seeked", "payload": ["seekedTime": 4.0]]
        XCTAssertEqual((QoSMetrics.strippingQoS(other)["payload"] as? [String: Double]), ["seekedTime": 4.0])
    }

    // MARK: - Sender: payload shape

    func testHeartbeatWithoutQoSHasNoPayload() {
        let capture = CapturingLogger()
        let sender = AnalyticsEventSender(logger: capture)
        sender.sendInitEvent(expectedStartTime: 0)
        sender.sendLoadingEvent()
        sender.sendLoadedEvent(playhead: 0, duration: 10_000)
        sender.sendPlayingEvent(playhead: 0, duration: 10_000)
        sender.sendHeartbeatEvent(playhead: 5_000, duration: 10_000)
        sender.sendHeartbeatEvent(playhead: 6_000, duration: 10_000, droppedFrames: 4)
        sender.sendStoppedEvent(playhead: 10_000, duration: 10_000, reason: .ended, droppedFrames: 4)
        let heartbeats = capture.events(named: "heartbeat")
        XCTAssertEqual(heartbeats.count, 2)
        XCTAssertNil(heartbeats[0]["payload"])
        XCTAssertEqual(heartbeats[1]["payload"] as? [String: Int], ["droppedFrames": 4])
        let stopped = capture.events(named: "stopped").first?["payload"] as? [String: Any]
        XCTAssertEqual(stopped?["reason"] as? String, "ended")
        XCTAssertEqual(stopped?["droppedFrames"] as? Int, 4)
        XCTAssertNil(stopped?["liveLatencyMs"])
    }

    // MARK: - Dropped frames

    func testDroppedFramesSumsKnownValuesAndSkipsUnknown() {
        XCTAssertEqual(QoSMetrics.droppedFrames(fromAccessLogValues: [2, -1, 5]), 7)
        XCTAssertEqual(QoSMetrics.droppedFrames(fromAccessLogValues: [0]), 0)
        XCTAssertNil(QoSMetrics.droppedFrames(fromAccessLogValues: []))
        XCTAssertNil(QoSMetrics.droppedFrames(fromAccessLogValues: [-1, -1]))
    }

    func testSessionTotalNeverDecreasesAcrossItems() {
        final class Item {}
        let a = Item(), b = Item()
        var total = DroppedFramesTotal()
        XCTAssertNil(total.update(item: ObjectIdentifier(a), itemFrames: nil))
        XCTAssertEqual(total.update(item: ObjectIdentifier(a), itemFrames: 7), 7)
        XCTAssertEqual(total.update(item: ObjectIdentifier(a), itemFrames: 5), 7, "a shrinking log does not lower the total")
        XCTAssertEqual(total.update(item: ObjectIdentifier(b), itemFrames: 0), 7, "the new item starts from zero")
        XCTAssertEqual(total.update(item: ObjectIdentifier(b), itemFrames: nil), 7)
        XCTAssertEqual(total.update(item: ObjectIdentifier(b), itemFrames: 3), 10)
        withExtendedLifetime((a, b)) {}
    }

    // MARK: - Live latency

    func testLiveLatency() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(QoSMetrics.liveLatencyMilliseconds(isLive: true, now: now, programDate: now.addingTimeInterval(-8.2)), 8200)
        XCTAssertNil(QoSMetrics.liveLatencyMilliseconds(isLive: true, now: now, programDate: nil))
        XCTAssertNil(QoSMetrics.liveLatencyMilliseconds(isLive: true, now: now, programDate: now.addingTimeInterval(1)),
                     "a date in the future is omitted")
        XCTAssertNil(QoSMetrics.liveLatencyMilliseconds(isLive: true, now: now, programDate: Date(timeIntervalSince1970: .nan)))
        XCTAssertEqual(QoSMetrics.liveLatencyMilliseconds(isLive: true, now: now, programDate: now), 0)
    }

    func testVODNeverReportsLatency() {
        let now = Date()
        XCTAssertNil(QoSMetrics.liveLatencyMilliseconds(isLive: false, now: now, programDate: now.addingTimeInterval(-8.2)))
    }
}
