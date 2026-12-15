//
//  PlaybackIssue.swift
//  VideoStreamTracker
//
//  Maps AVPlayer problems to the EPAS `error` and `warning` payloads (#74).
//  Pure helpers, kept free of AVPlayer so they can be unit-tested directly.
//

import Foundation

/// A playback problem in EPAS terms: `{ category, code, message? }`. `code` is required by EPAS,
/// so it is never empty; `message` is left out when there is none.
internal struct PlaybackIssue: Equatable {
    static let unknownCode = "unknown"

    let category: String
    let code: String
    let message: String?

    /// A fatal failure: the player item failed or could not play to its end. Sent as `error`.
    static func fatal(_ error: Error?) -> PlaybackIssue {
        let nsError = error.map { $0 as NSError }
        return PlaybackIssue(category: "AVPlayerError",
                             code: code(domain: nsError?.domain, status: nsError?.code),
                             message: nonEmpty(nsError?.localizedDescription))
    }

    /// An entry in the player item's error log. AVPlayer logs these for problems it works around
    /// (a missing segment, a failed variant) and keeps playing, so it is sent as `warning`.
    static func errorLogEntry(domain: String?, statusCode: Int?, comment: String?) -> PlaybackIssue {
        PlaybackIssue(category: "AVPlayerItemErrorLog",
                      code: code(domain: domain, status: statusCode),
                      message: nonEmpty(comment))
    }

    var payload: [String: Any] {
        var payload: [String: Any] = ["category": category, "code": code]
        if let message { payload["message"] = message }
        return payload
    }

    /// `domain:status`, e.g. `CoreMediaErrorDomain:-12938`.
    private static func code(domain: String?, status: Int?) -> String {
        guard let domain = nonEmpty(domain) else {
            return status.map(String.init) ?? unknownCode
        }
        return status.map { "\(domain):\($0)" } ?? domain
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}
