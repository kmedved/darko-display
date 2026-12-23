// Derived from Sill (github.com/Saffsanity/sill) Sources/StreamProtocol/SafeText.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

/// Text from another app or the other end (a menu's title, its shortcut, an app's name) before it is shown,
/// sent, logged or cached.
public enum SafeText {
    /// `text` as one clean line. Whitespace of every kind becomes one space, other control and format
    /// characters are removed (the bidirectional overrides and isolates among them, and zero-width
    /// characters), the ends are trimmed, and at most `limit` characters (grapheme clusters, so a letter
    /// and its combining marks or an emoji stay whole) and `maxBytes` UTF-8 bytes are kept.
    public static func label(_ text: String, limit: Int = 64, maxBytes: Int = .max) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for s in text.unicodeScalars {
            if s.properties.isWhitespace {
                pendingSpace = !scalars.isEmpty
                continue
            }
            switch s.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            default: break
            }
            if pendingSpace { scalars.append(" "); pendingSpace = false }
            scalars.append(s)
        }
        var out = String(String(scalars).prefix(limit))
        while out.utf8.count > maxBytes || out.last == " " { out.removeLast() }
        return out
    }
}
