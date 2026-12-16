//
//  TrackSelection.swift
//  VideoStreamTracker
//
//  The selected audio or subtitle track, for `audio_track_changed` and `text_track_changed`
//  (EPAS 0.9.0, #76).
//

import AVFoundation
import Foundation

/// What is selected in one media selection group.
internal struct TrackSelection: Equatable {
    enum Kind { case audio, text }

    let kind: Kind
    var enabled = false
    var language: String?
    var label: String?
    var isCaptions = false
    var isForced = false

    /// Nothing selected: `{ enabled: false }` and no other field.
    static func off(_ kind: Kind) -> TrackSelection { TrackSelection(kind: kind) }

    /// `option` is nil when nothing in the group is selected.
    static func selected(_ option: AVMediaSelectionOption?, kind: Kind) -> TrackSelection {
        guard let option else { return .off(kind) }
        return TrackSelection(
            kind: kind,
            enabled: true,
            language: option.extendedLanguageTag ?? option.locale?.identifier,
            label: option.displayName,
            isCaptions: option.mediaType == .closedCaption
                || option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility),
            isForced: option.hasMediaCharacteristic(.containsOnlyForcedSubtitles))
    }

    /// Codec and channels are left out: `AVMediaSelectionOption` does not expose them reliably.
    var payload: [String: Any] {
        var payload: [String: Any] = ["enabled": enabled]
        guard enabled else { return payload }
        // "und" is the tag for an undetermined language, so it says nothing.
        if let language, !language.isEmpty, language != "und" { payload["language"] = language }
        if let label, !label.isEmpty { payload["label"] = label }
        if kind == .text {
            payload["kind"] = isCaptions ? "captions" : "subtitles"
            if isForced { payload["forced"] = true }
        }
        return payload
    }
}

/// Remembers the last selection per kind, so only real changes are sent.
internal struct TrackSelectionHistory {
    private var audio: TrackSelection?
    private var text: TrackSelection?

    /// True when `selection` differs from the last one of its kind (or is the first).
    mutating func isChange(_ selection: TrackSelection) -> Bool {
        switch selection.kind {
        case .audio:
            guard selection != audio else { return false }
            audio = selection
        case .text:
            guard selection != text else { return false }
            text = selection
        }
        return true
    }
}
