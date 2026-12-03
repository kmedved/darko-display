// DarkoAudio — ScreenCaptureKit filters for the audio stream: built on a physical display, with exclusions.
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

/// A display the audio filter may be built on, as CoreGraphics describes it. Pure, for the choice below.
public struct AudioDisplayCandidate: Equatable, Sendable {
    public var id: UInt32
    public var isMain: Bool
    public var isBuiltin: Bool
    /// It mirrors another display (CGDisplayMirrorsDisplay is not null): a mirror set's secondary.
    public var mirrorsAnother: Bool

    public init(id: UInt32, isMain: Bool = false, isBuiltin: Bool = false, mirrorsAnother: Bool = false) {
        self.id = id
        self.isMain = isMain
        self.isBuiltin = isBuiltin
        self.mirrorsAnother = mirrorsAnother
    }
}

/// Which display the audio capture is built on. ScreenCaptureKit needs a display in every filter, and a
/// stream whose display disappears stops with −3815 (Sill #365): Glass Act's virtual display comes and
/// goes with a session, and physical displays mirroring it may vanish from the shareable content. So the
/// desktop audio filter is built on a physical display, never on one the caller avoids.
public enum AudioDisplayChoice {
    /// The display to build on, or nil for no candidates. In order: `preferring` if it is eligible (not
    /// avoided, not a mirror's secondary); the main display, the built-in display, then any eligible one;
    /// then any display not avoided; and only when every display is avoided (the physical ones all
    /// mirror the virtual one) the first candidate, as a last resort the retry backstop covers.
    public static func choose(_ candidates: [AudioDisplayCandidate], avoiding: Set<UInt32> = [],
                              preferring: UInt32? = nil) -> UInt32? {
        let eligible = candidates.filter { !avoiding.contains($0.id) && !$0.mirrorsAnother }
        if let preferring, eligible.contains(where: { $0.id == preferring }) { return preferring }
        if let main = eligible.first(where: \.isMain) { return main.id }
        if let builtin = eligible.first(where: \.isBuiltin) { return builtin.id }
        if let any = eligible.first { return any.id }
        if let notAvoided = candidates.first(where: { !avoiding.contains($0.id) }) { return notAvoided.id }
        return candidates.first?.id
    }
}

#if os(macOS)
public import ScreenCaptureKit
import CoreGraphics
import Foundation

/// The filters `AudioCapture` takes. Each returns the display it was built on, which belongs in the
/// `AudioKey` (`.desktop(display:)`, `.app(pid:display:name:)`): when the Host's displays change, a key
/// computed again tells the pipeline whether the capture must be rebuilt on another display.
public enum AudioCaptureFilter {
    public struct Failure: AudioSourceFailure {
        public let description: String
    }

    /// The whole Mac's sound: every app but the Host itself and those whose bundle ID is in
    /// `excludingBundleIDs` (the Viewer's, for a Viewer on the same Mac: its playout would be captured and
    /// sent back), built on a physical display (`AudioDisplayChoice`), never one in `avoiding` (Glass
    /// Act's virtual display) unless no other exists.
    public static func desktop(excludingBundleIDs: Set<String> = [], avoiding: Set<CGDirectDisplayID> = [],
                               preferring: CGDirectDisplayID? = nil) async throws -> (filter: SCContentFilter, displayID: CGDirectDisplayID) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = pick(content.displays, avoiding: avoiding, preferring: preferring) else {
            throw Failure(description: "no display to build the audio capture on")
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter {
            $0.processID == ownPID || excludingBundleIDs.contains($0.bundleIdentifier)
        }
        return (SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: []), display.displayID)
    }

    /// One app's sound (all its windows: ScreenCaptureKit filters audio per app), built on `displayID` (the
    /// display holding the shared window) when it is there, else on a physical display as for the desktop.
    public static func app(pid: pid_t, displayID: CGDirectDisplayID?, avoiding: Set<CGDirectDisplayID> = []) async throws
        -> (filter: SCContentFilter, displayID: CGDirectDisplayID) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let app = content.applications.first(where: { $0.processID == pid }) else {
            throw Failure(description: "the app (pid \(pid)) is not among the shareable applications")
        }
        let display = content.displays.first { $0.displayID == displayID }
            ?? pick(content.displays, avoiding: avoiding, preferring: nil)
        guard let display else { throw Failure(description: "no display to build the audio capture on") }
        return (SCContentFilter(display: display, including: [app], exceptingWindows: []), display.displayID)
    }

    /// The CoreGraphics description of a display, for `AudioDisplayChoice`.
    public static func candidate(_ id: CGDirectDisplayID) -> AudioDisplayCandidate {
        AudioDisplayCandidate(id: id, isMain: CGDisplayIsMain(id) != 0, isBuiltin: CGDisplayIsBuiltin(id) != 0,
                              mirrorsAnother: CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay)
    }

    private static func pick(_ displays: [SCDisplay], avoiding: Set<CGDirectDisplayID>, preferring: CGDirectDisplayID?) -> SCDisplay? {
        let chosen = AudioDisplayChoice.choose(displays.map { candidate($0.displayID) }, avoiding: avoiding, preferring: preferring)
        return displays.first { $0.displayID == chosen }
    }
}
#endif
