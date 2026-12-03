// DarkoAudio — one-line, bounded labels ("Safari") for AUDIO_FORMAT and AUDIO_STATE.
//
// Derived from Sill (https://github.com/Saffsanity/sill @16a7d44): Sources/StreamProtocol/SafeText.swift.
// Copyright 2026 Noah Saffer. Licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE).
// Modifications Copyright 2026 darko-display contributors, under the same license.
//
// Changes from Sill (Apache-2.0 §4(b)):
// - Renamed SafeText.label to AudioLabel.clean; kept only the label function.
// - The limit is in UTF-8 bytes as well as characters (the wire's `labelLen u8` is a byte count, at
//   most 64): characters are kept whole until the next would pass either bound.

/// Text the other side supplies (an app's name) before it reaches a log line or the UI. An app may be
/// named anything: newlines that forge log lines, bidirectional overrides, or a megabyte of name.
public enum AudioLabel {
    /// The longest label on the wire, in UTF-8 bytes (`labelLen u8`, ≤ 64).
    public static let maxBytes = 64

    /// `text` as a one-line label: whitespace of every kind becomes one space, other control and format
    /// characters are removed (the bidirectional overrides and isolates, zero-width characters), runs of
    /// spaces collapse to one, the ends are trimmed, and whole characters are kept while the result fits
    /// `maxBytes` UTF-8 bytes. Empty when nothing printable was given. Idempotent.
    public static func clean(_ text: String, maxBytes: Int = maxBytes) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for s in text.unicodeScalars {
            if s.properties.isWhitespace || s.properties.generalCategory == .lineSeparator
                || s.properties.generalCategory == .paragraphSeparator {
                pendingSpace = !scalars.isEmpty
                continue
            }
            switch s.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned:
                continue
            default:
                break
            }
            if pendingSpace { scalars.append(" "); pendingSpace = false }
            scalars.append(s)
        }
        let whole = String(scalars)
        guard whole.utf8.count > maxBytes else { return whole }
        // By characters, so a letter and its combining marks or an emoji stay whole.
        var out = ""
        var bytes = 0
        for c in whole {
            let n = c.utf8.count
            if bytes + n > maxBytes { break }
            out.append(c)
            bytes += n
        }
        while out.last == " " { out.removeLast() }
        return out
    }
}
