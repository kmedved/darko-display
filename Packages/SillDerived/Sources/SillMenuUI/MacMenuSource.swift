// Derived from Sill (github.com/Saffsanity/sill) Sources/StreamProtocol/MacMenu.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

public import DarkoCore

/// Words a menu shows instead of its items: the Host's refusal ("The menus changed. Open the menu
/// again."), or the glue's own (a timeout, not connected).
public struct MacMenuNote: Error, Hashable, Sendable {
    public var text: String
    public init(_ text: String) { self.text = text }
}

/// What came of a press.
public enum MacMenuPressOutcome: Hashable, Sendable {
    /// The Host pressed it (or the app took longer than the timeout to answer: a dialog may be open).
    /// Nothing is shown: the Mac's picture says what happened.
    case pressed
    /// Not pressed, and why, in words the user is told (VoiceOver's announcement, a haptic).
    case refused(MacMenuNote)
}

/// Where the Mac's menus come from: darko-display's session glue (DarkoMenuSource over
/// DarkoViewerSession's MENUBAR_REQUEST / MENUBAR_INVOKE), or a stand-in. Main actor. Each call
/// returns exactly once: its answer, the Host's refusal, or the glue's timeout as a note.
@MainActor
public protocol MacMenuSource: AnyObject {
    /// The items of the menu at `path`, which the Viewer shows under `shownTitle`, in `version`. The Host
    /// reads it only while the item at `path` still has that title.
    func fetch(path: [UInt16], shownTitle: String, version: UInt32) async -> Result<DarkoMenuBarTree, MacMenuNote>
    /// Press the item at `path`, shown as `shownTitle`, in `version`, of the app `appPID`. The Host
    /// presses it only while its title is still that one.
    func press(path: [UInt16], shownTitle: String, version: UInt32, appPID: Int32) async -> MacMenuPressOutcome
}
