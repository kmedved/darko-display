// DarkoEngine — what DarkoViewerSession plays the Mac's sound through: DarkoAudio's `AudioOutput`, or a stand-in.

public import DarkoAudioWire
public import DarkoAudioPlayout

/// The Viewer's sound output, as the session drives it. Every call may come from any thread.
public protocol DarkoAudioPlayback: AnyObject, Sendable {
    /// A new connection: nothing of the last one's sound is kept. `away`: the path is WAN or relayed.
    func sessionStarted(away: Bool)
    /// The connection ended.
    func sessionEnded()
    /// The local mute (the Host keeps sending).
    func setMuted(_ on: Bool)
    /// The microphone's temporary mute. An output with its own route mute keeps it separate.
    func setMicrophoneMuted(_ on: Bool, userMuted: Bool)
    /// The Viewer's scene (iOS) or window went to the background (`false`) or came back. Never the path's away.
    func setSceneForeground(_ on: Bool)
    /// This Viewer's Picture in Picture: while it plays (`active`, not `paused`) the sound is heard with the app in
    /// the background; paused or stopped, the scene's foreground rules again.
    func setPictureInPicture(active: Bool, paused: Bool)
    /// App Lock locked (`true`) or opened: locked, nothing is heard (in front or in Picture in Picture), at once
    /// with no fade.
    func setAppLocked(_ locked: Bool)
    /// The path became WAN or relayed (`true`), or local again: the jitter target's floor.
    func setAway(_ on: Bool)
    /// The panel's refresh period, seconds.
    func setRefresh(_ seconds: Double)
    /// The link's median round trip, milliseconds (nil: unknown): rule 13's clock-step threshold.
    func rtt(median ms: Int?)
    /// A picture flipped: its Host capture stamps and the Viewer's time at the flip (lip sync).
    func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64)
    /// Called when the output mutes itself (iOS: headphones taken out), so its owner's mute can say so.
    @MainActor var onRouteMuted: (() -> Void)? { get set }
    /// One message of the darko stream and when it arrived (Viewer mach µs).
    func receive(_ message: AudioStreamMessage, arrivalUS: UInt64?)
}

extension DarkoAudioPlayback {
    public func setMicrophoneMuted(_ on: Bool, userMuted: Bool) { setMuted(on || userMuted) }
}

extension AudioOutput: DarkoAudioPlayback {
    public func setMicrophoneMuted(_ on: Bool, userMuted _: Bool) { setMicrophoneMuted(on) }
}
