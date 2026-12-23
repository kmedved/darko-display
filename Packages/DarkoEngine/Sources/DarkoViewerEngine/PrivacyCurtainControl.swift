// DarkoEngine: the Viewer's Privacy Curtain switch, for DarkoViewer (Mac) and DarkoDisplay (iOS).

public import Observation
public import DarkoCore

/// The Privacy Curtain of the Mac a session is with, across the dials that keep that session alive.
///
/// A saved Mac's "Curtain Screen While Connected" (`HostRecordV1.curtainOnConnect`) raises it once each connection's
/// `EXT_HELLO` offers it. A choice made during a session carries over to the app's own redials of that Mac (the Host
/// keeps the curtain up through a short grace when the session drops); a new Connect starts from the saved setting,
/// and a curtain taken back at the Mac is never raised again by a redial.
@MainActor
@Observable
public final class PrivacyCurtainControl {
    private let session: DarkoViewerSession
    /// What the person last chose in this run of dials (nil: nothing yet, so the saved Mac's setting applies).
    private var wanted: Bool?
    /// The `CURTAIN_SET` the Host hasn't answered yet.
    private var pending: (seq: UInt16, enabled: Bool)?
    @ObservationIgnored private var seq: UInt16 = 0
    /// Which Mac the run of dials is for (canonical; nil until a trust-on-first-use dial has seen its key).
    @ObservationIgnored private var fingerprint: String?
    @ObservationIgnored private var appliedThisDial = false
    @ObservationIgnored public var onLog: ((String) -> Void)?

    public init(session: DarkoViewerSession) {
        self.session = session
    }

    /// The Host offers the curtain on this connection (both `EXT_HELLO`s carry the bit).
    public var isOffered: Bool { session.activeFeatures.contains(.privacyCurtain) }

    /// What was asked of the Host and it hasn't answered yet.
    public var asked: Bool? { pending?.enabled }

    /// The curtain as the Host last reported it.
    public var state: DarkoCurtainState? { session.curtainState }

    /// Up on the Mac now (as the Host last said), or the answer to what was just asked is still on its way.
    public var isOn: Bool { asked ?? state?.active ?? false }

    // MARK: The dial

    /// A dial began, pinned to `fingerprint` (nil or empty: trust on first use). One to another Mac than the last
    /// starts from that Mac's saved setting.
    public func dialWillStart(fingerprint: String?) {
        appliedThisDial = false
        pending = nil
        let fp = Self.canonical(fingerprint)
        guard fp == nil || fp != self.fingerprint else { return }
        self.fingerprint = fp
        wanted = nil
    }

    /// The dial's connection ended. Unless the app redials the same Mac, the run is over: the next Connect starts from
    /// the saved setting.
    public func dialEnded(redials: Bool) {
        pending = nil
        guard !redials else { return }
        fingerprint = nil
        wanted = nil
    }

    /// The Host's `EXT_HELLO` is in, on a connection to the Mac with this key: once a dial, asks for the curtain when
    /// this run wants it. The saved setting's raise is no choice of the person's: a redial reads the setting again.
    /// Nothing is sent to leave it off.
    public func extHelloArrived(fingerprint: String?, curtainOnConnect: Bool) {
        guard isOffered, !appliedThisDial else { return }
        appliedThisDial = true
        if let fp = Self.canonical(fingerprint) { self.fingerprint = fp }
        if wanted ?? curtainOnConnect { ask(true) }
    }

    private static func canonical(_ fingerprint: String?) -> String? {
        fingerprint.flatMap { $0.isEmpty ? nil : HostFingerprint.canonical($0) }
    }

    // MARK: Asking

    /// The person's switch. False when the Host doesn't offer the curtain on this connection.
    @discardableResult
    public func set(_ enabled: Bool) -> Bool {
        guard ask(enabled) else { return false }
        wanted = enabled
        return true
    }

    @discardableResult
    private func ask(_ enabled: Bool) -> Bool {
        seq = seq == .max ? 1 : seq + 1 // 0 is the Host's unsolicited state
        guard session.sendCurtainSet(DarkoCurtainSet(seq: seq, enabled: enabled)) else { return false }
        pending = (seq, enabled)
        onLog?("darko: privacy curtain \(enabled ? "on" : "off") asked (seq \(seq))")
        return true
    }

    /// Every `CURTAIN_STATE` (`DarkoViewerSession.onCurtainState`).
    public func stateArrived(_ state: DarkoCurtainState) {
        // `off` is no answer to a raise: the Host is still keeping the curtain out of its capture, and says next that it
        // is up, or why it can't be.
        if let asked = pending, state.seq == asked.seq, !(asked.enabled && state.status == .off) { pending = nil }
        // Someone unlocked at the Mac: it stays theirs, and no redial of this run raises the curtain again.
        if state.status == .takenBack { wanted = false }
        onLog?("darko: privacy curtain \(state.active ? "up" : "down"): \(state.status) seq \(state.seq) "
            + "epoch \(state.epoch) screens \(state.screens) flags 0x\(String(state.flags.rawValue, radix: 16))")
    }
}
