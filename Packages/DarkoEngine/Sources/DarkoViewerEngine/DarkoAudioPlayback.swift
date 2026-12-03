// DarkoEngine — what DarkoViewerSession plays the Mac's sound through: DarkoAudio's `AudioOutput`, or a stand-in.

public import DarkoAudioWire
public import DarkoAudioPlayout

/// The Viewer's sound output, as the session drives it. Every call may come from any thread.
public protocol DarkoAudioPlayback: AnyObject, Sendable {
    /// A new connection: nothing of the last one's sound is kept.
    func sessionStarted(away: Bool)
    /// The connection ended.
    func sessionEnded()
    /// The local mute (the Host keeps sending).
    func setMuted(_ on: Bool)
    /// The Viewer's scene (iOS) or window went to the background (`false`) or came back.
    func setSceneForeground(_ on: Bool)
    /// A picture flipped: its Host capture stamps and the Viewer's time at the flip (lip sync).
    func picturePresented(captureTimestampsUS: [UInt64], presentedUS: UInt64)
    /// One message of the darko stream and when it arrived (Viewer mach µs).
    func receive(_ message: AudioStreamMessage, arrivalUS: UInt64?)
}

extension AudioOutput: DarkoAudioPlayback {}
