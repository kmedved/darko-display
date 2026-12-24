// darko-display: when this device may be the Mac's microphone, and what ends it (Use as Mac Mic). Pure: the app
// (Apps/iOS/Darko/RemoteMicEngine.swift, SessionModel) reports what happens and does what this says.
//
// Whatever ends a session ends it for good. Only the person starts one again; the one exception, a Mac that may start it
// by itself ("Always", with this device's own setting on), is off from the first thing that cut a session short until
// the person has started one again.

/// What a start depends on, as it is now.
public struct RemoteMicConditions: Equatable, Sendable {
    /// In session with a Mac whose owner approved this device.
    public var connected: Bool
    /// `DarkoFeatures.remoteMic` is in force.
    public var negotiated: Bool
    /// The Host's last `REMOTE_MIC_CAPS`.
    public var caps: DarkoRemoteMicCaps?
    public var foreground: Bool
    /// This app's lock is open.
    public var unlocked: Bool
    public var macLocked: Bool
    /// Dictation on this device has the microphone.
    public var dictating: Bool

    public init(connected: Bool = false, negotiated: Bool = false, caps: DarkoRemoteMicCaps? = nil,
                foreground: Bool = false, unlocked: Bool = false, macLocked: Bool = false, dictating: Bool = false) {
        self.connected = connected
        self.negotiated = negotiated
        self.caps = caps
        self.foreground = foreground
        self.unlocked = unlocked
        self.macLocked = macLocked
        self.dictating = dictating
    }
}

/// Why a start is refused.
public enum RemoteMicRefusal: Equatable, Sendable, CaseIterable {
    case notConnected
    /// The Host is from before the remote mic.
    case notOffered
    case background
    case appLocked
    case macLocked
    case dictating
    case offOnHost
    case driverMissing
    /// View Only, or the Host says no for a reason of its own (`caps.reason`).
    case notAllowed
}

public struct RemoteMicPolicy: Equatable, Sendable {
    /// Something that ends a session.
    public enum Event: Equatable, Sendable, CaseIterable {
        case stopTapped, leftForeground, appLocked, macLocked, disconnected, audioInterrupted, audioRouteChanged,
             dictationStarted, demotedToViewOnly, hostEnded

        /// What the Host is told; nil when it ended the session itself.
        var reason: DarkoRemoteMicStopReason? {
            switch self {
            case .stopTapped: .user
            case .leftForeground: .background
            case .appLocked, .macLocked: .locked
            case .audioInterrupted: .interruption
            case .audioRouteChanged: .routeChange
            case .dictationStarted: .dictation
            case .disconnected: .disconnect
            case .demotedToViewOnly, .hostEnded: nil
            }
        }
    }

    /// A stop to carry out: `tell` is what goes to the Host, if anything.
    public struct Stop: Equatable, Sendable {
        public var sessionID: UInt32
        public var tell: DarkoRemoteMicStopReason?
    }

    /// The session on, or being started (0: none).
    public private(set) var sessionID: UInt32 = 0
    /// A session was cut short by something other than its person: the Mac starts none by itself until they start one.
    public private(set) var cutShort = false
    /// The person answered the Mac app listening now (used it, stopped it, waved it away): not asked again until it
    /// stops.
    private var answered = false
    private var listening = false

    public init() {}

    public var isOn: Bool { sessionID != 0 }

    /// Why a session can't start now (nil: it can).
    public static func refusal(_ c: RemoteMicConditions) -> RemoteMicRefusal? {
        guard c.connected else { return .notConnected }
        guard c.negotiated, let caps = c.caps else { return .notOffered }
        guard c.foreground else { return .background }
        guard c.unlocked else { return .appLocked }
        guard !c.macLocked else { return .macLocked }
        guard !c.dictating else { return .dictating }
        guard caps.mode != .off else { return .offOnHost }
        guard caps.driverInstalled else { return .driverMissing }
        return caps.canUse ? nil : .notAllowed
    }

    /// The person starts one, as `sessionID` (not 0). Nil: started; the caller stops dictation first.
    public mutating func start(sessionID: UInt32, _ c: RemoteMicConditions) -> RemoteMicRefusal? {
        if let refusal = Self.refusal(c) { return refusal }
        self.sessionID = sessionID
        cutShort = false
        answered = true
        return nil
    }

    /// The Mac starts one, as `sessionID`: an app there is listening, its owner said Always and `allowedHere` this
    /// device's person did too. True when it did.
    public mutating func startForMac(sessionID: UInt32, allowedHere: Bool, _ c: RemoteMicConditions) -> Bool {
        guard allowedHere, c.caps?.mode == .always, asks(c), !cutShort else { return false }
        self.sessionID = sessionID
        answered = true
        return true
    }

    /// "Your Mac is listening" shows: an app there records from the microphone, nothing is on, and a tap would start it.
    public func asks(_ c: RemoteMicConditions) -> Bool {
        !isOn && !answered && c.caps?.listeningNow == true && Self.refusal(c) == nil
    }

    /// The person closed "Your Mac is listening".
    public mutating func dismissed() { answered = true }

    /// The Host's caps changed: the next app to listen there is a new question.
    public mutating func capsArrived(_ caps: DarkoRemoteMicCaps?) {
        let now = caps?.listeningNow == true
        if now != listening { answered = isOn }
        listening = now
    }

    /// `event` ends the session, if one is on.
    public mutating func end(_ event: Event) -> Stop? {
        guard isOn else { return nil }
        defer { sessionID = 0 }
        // Cut short, the Mac may still be listening: a tap away again.
        cutShort = event != .stopTapped
        answered = event == .stopTapped
        return Stop(sessionID: sessionID, tell: event.reason)
    }

    /// Aborts a start that hasn't reached the Mac yet (consent or caps changed while opening): nothing was transmitted,
    /// so `cutShort` is untouched and the listening banner may still show if appropriate.
    public mutating func cancelPendingStart() {
        guard isOn else { return }
        sessionID = 0
        answered = false
    }
}
