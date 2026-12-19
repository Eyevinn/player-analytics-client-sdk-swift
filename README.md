# player-analytics-client-sdk-swift
### a.k.a. VideoStreamTracker

This is a Swift SDK package for the Eyevinn Player Analytics Specification (EPAS).

The Swift SDK uses the [Eyevinn Player Analytics Eventsink](https://www.liivo.ai/service/eyevinn-player-analytics-eventsink.html) to send events and it is easily added to your project through the [Swift Package Manager](https://swift.org/package-manager/).

You can read more about Eyevinn Open Source Cloud [here](https://docs.osaas.io/osaas.wiki/Home.html).

Where the data goes: [Open Analytics](https://analytics.apps.osaas.io/?utm_source=github&utm_medium=readme&utm_campaign=analytics&utm_content=sdk-swift) creates the whole pipeline (eventsink, worker, ClickHouse, Grafana) for you and shows startup time, rebuffering and failures per device and title;
see the [live demo](https://analytics.apps.osaas.io/demo?utm_source=github&utm_medium=readme&utm_campaign=analytics&utm_content=sdk-swift). Use your pipeline's eventsink URL as `eventSinkUrl`.

----

The easiest way to get started is to add the SDK to your project using the Swift Package Manager.

### Adding the SDK to you project.
Click on `File` -> `Swift Packages` -> `Add Package Dependency...` and add the following URL: https://github.com/Eyevinn/player-analytics-client-sdk-swift

### Usage
```swift
...

import VideoStreamTracker

...

    private let player = AVPlayer(url: URL(string: "https://path/to/video.m3u8")!)
    private var logger: AVPlayerEventLogger

...

let logger = AVPlayerEventLogger(
    player: player,
    eventSinkUrl: URL(string: "https://YOUR-EVENTSINK-URL")!) // your pipeline's eventsink URL

...

    var body: some View {
        VStack {
            VideoPlayer(player: player)

            Button("Play") {
                player.play()
            }
            Button("Pause") {
                player.pause()
            }
        }
        .padding()
    }
}
```
### SGAI ad tracking (opt-in)
SGAI (Server-Guided Ad Insertion) ad tracking is off by default. Turn it on when you create the logger (iOS / tvOS 15 and later):
```swift
let logger = AVPlayerEventLogger(
    player: player,
    eventSinkUrl: URL(string: "https://YOUR-EVENTSINK-URL")!, // your pipeline's eventsink URL
    enableSGAIAdTracking: true)
```
The SDK then follows the ad breaks AVPlayer plays as HLS interstitials (`#EXT-X-DATERANGE` with `CLASS="com.apple.hls.interstitial"` and `X-ASSET-LIST`), reads the tracking URLs from each break's asset list (`X-AD-CREATIVE-SIGNALING`), and calls them as the ads play:

| Event | When |
|---|---|
| `podStart` / `podEnd` | The ad break starts / ends |
| `impression`, `start` | An ad starts playing |
| `firstQuartile`, `midpoint`, `thirdQuartile` | 25 %, 50 %, 75 % of the ad |
| `complete` | The ad plays to its end |
| `pause`, `resume` | The viewer pauses / resumes during an ad |

Each tracking URL gets a `GET` with an `X-Ad-Key` header, the same as the Android SDK. Tracking URLs are kept per ad, keyed `pod_<breakId>` for the break and `<breakId>_0_<index>` for its ads, where `breakId` is the `EXT-X-DATERANGE` `ID`. You can read them, or set your own before the break plays:
```swift
logger.setAdTrackingUrls(
    ["impression": ["https://tracking.example.com/impression"],
     "complete": ["https://tracking.example.com/complete"]],
    forAd: "break-1_0_0")
let urls = logger.trackingUrls(forAd: "break-1_0_0")
```
Note that a break's asset list, when it loads, replaces URLs set for that break's keys.

### Content, device and time zone fields
Tell the SDK what is playing, so the dashboard can break numbers down by title:
```swift
let logger = AVPlayerEventLogger(
    player: player,
    eventSinkUrl: URL(string: "https://YOUR-EVENTSINK-URL")!, // your pipeline's eventsink URL
    contentId: "vinn-1",
    contentTitle: "VINN")

// When the player moves to another item:
logger.setContent(id: "next-2", title: "Next episode")
```
Every `metadata` event carries:
- `contentId`, `contentTitle`: as set above; omitted when not set.
- `deviceType`: the device class: `mobile` (iPhone, iPod), `tablet` (iPad), `tv` (Apple TV) or `desktop` (an iOS app running on a Mac). Same vocabulary as the Web SDK. Omitted if the class cannot be determined.
- `deviceModel`: the model identifier, e.g. `iPhone18,1` or `AppleTV14,1`. On a simulator this is the simulated model, not the host CPU.
- `platform`: `iOS`, `iPadOS` or `tvOS`.
- `timeZone`: the device's IANA time zone (e.g. `Europe/Stockholm`), from which hosted Open Analytics derives the country. Send another with `logger.setTimeZone("...")`.

### Dropped frames and live latency (EPAS 0.8.0)
When the eventsink answers `init` with an `epasVersion` of 0.8.0 or later, the SDK adds quality fields:
- `heartbeat.payload.droppedFrames`: the session's dropped video frames so far, from the player item's access log (`numberOfDroppedVideoFrames`, unknown values skipped). It never decreases within a session, also when the player moves to another item. Omitted when AVFoundation reports no known count.
- `heartbeat.payload.liveLatencyMs`: live content only. How far behind the live edge's wall clock the viewer is: now minus the item's `currentDate()`, in milliseconds. This needs `EXT-X-PROGRAM-DATE-TIME` in the HLS playlist; without it the field is omitted. Never sent for VOD.
- `stopped.payload.droppedFrames`: the session total, next to `reason`.

`totalFrames` is not available from AVFoundation and is never sent, so iOS/tvOS views count towards "views with dropped frames" but not towards a dropped-frame percentage.

With an older eventsink (or one that does not report `epasVersion`), `heartbeat` and `stopped` are sent exactly as before: no heartbeat payload, and `reason` only on `stopped`.

### Audio and subtitle tracks (EPAS 0.9.0)
When the eventsink answers `init` with an `epasVersion` of 0.9.0 or later, the SDK sends `audio_track_changed` and `text_track_changed`: once when the item is ready, and then each time the selection changes.
- `enabled`: whether a track is selected. With subtitles off the payload is only `{ "enabled": false }`.
- `language` and `label`: as AVFoundation gives them, e.g. `sv` and `Svenska`. `label` follows the device's language.
- `text_track_changed` also has `kind` (`subtitles` or `captions`) and, for a forced subtitle track, `forced: true`.

A stream that doesn't declare its audio tracks sends no `audio_track_changed`. An older eventsink gets neither event.

### Errors and warnings
- `error` is fatal: the player item failed, or playback could not continue to the end. The SDK then sends `stopped` with reason `error` and the session is over. `category` is `AVPlayerError` and `code` is the error's `domain:code`, e.g. `NSURLErrorDomain:-1100`.
- `warning` is an entry in the player item's error log, e.g. a missing segment or a failed variant that AVPlayer works around. The session goes on. `category` is `AVPlayerItemErrorLog` and `code` is `domain:status`, e.g. `CoreMediaErrorDomain:-12938`.

A fatal failure is often logged first, so a `warning` can come just before the `error`. `code` is `unknown` when AVFoundation gives no domain or code.

### Demo project
There is a demo-project included in the repository. You can run it by opening the `EPAS_Demo.xcodeproj` file in Xcode. The demo project is a simple SwiftUI app that uses the SDK to send events to the Eyevinn Player Analytics Eventsink.

## Development setup

This section is for contributors working on the SDK itself (not integrators consuming it).

### Prerequisites
- macOS with Xcode 16 or later (the package declares `swift-tools-version: 6.0`).
- A Swift 6 toolchain. Verify with `swift --version`.
- Supported deployment targets are iOS 13+ and tvOS 13+ (see `Package.swift`). The library
  depends on `AVFoundation`/`AVKit`, so building and running the tests requires an Apple
  platform toolchain.

### Getting the source
```sh
git clone https://github.com/Eyevinn/player-analytics-client-sdk-swift.git
cd player-analytics-client-sdk-swift
```

### Building
The package has no external dependencies (`dependencies: []` in `Package.swift`), so a checkout
is ready to build immediately:
```sh
swift build
```

The single library product is `VideoStreamTracker`, built from `Sources/VideoStreamTracker`.

### Running the tests
Unit tests live in `Tests/VideoStreamTrackerTests` and use `XCTest`:
```sh
swift test
```

Because the test target imports `AVKit`, run the tests on macOS (via SwiftPM as above) or from
Xcode with an iOS/tvOS simulator selected (`File` -> `Open...` the package folder, then
`Product` -> `Test`, or `⌘U`).

### Running the sample app
A SwiftUI sample that exercises the SDK against a live Eventsink is included under `Sample/`.
Open `Sample/EPAS_Demo.xcodeproj` in Xcode and run the `EPAS_Demo` scheme on a simulator or
device.

### Project layout
| Path | Contents |
|------|----------|
| `Sources/VideoStreamTracker/` | The library: `AVPlayerEventLogger`, `AnalyticsEventSender`, `EventSinkPlayerLogger`, `StateMachine`. |
| `Tests/VideoStreamTrackerTests/` | `XCTest` unit tests. |
| `Sample/EPAS_Demo.xcodeproj` | SwiftUI demo app. |
| `Package.swift` | Swift Package Manager manifest. |

## License

This project is licensed under the MIT License. See the [LICENSE](LICENSE) file for details.

# About Eyevinn
We are [Eyevinn Technology](https://www.eyevinntechnology.se/), and we help companies in the TV, media, and entertainment sectors optimize costs and boost profitability through enhanced media solutions. We are independent in a way that we are not commercially tied to any platform or technology vendor. As our way to innovate and push the industry forward, we develop proof-of-concepts and tools. We share things we have learn and code as open-source.

With Eyevinn Open Source Cloud we enable to build solutions and applications based on Open Web Services and avoid being locked in with a single web service vendor. Our open-source solutions offer full flexibility with a revenue share model that supports the creators.

Read our blogs and articles here:

- [Developer blogs](https://dev.to/video)
- [Medium](https://eyevinntechnology.medium.com/)
- [OSC](https://www.liivo.ai/news.html)
- [LinkedIn](https://www.linkedin.com/company/eyevinn/)

Want to know more about Eyevinn, contact us at [info@eyevinn.se](mailto:info@eyevinn.se)!
