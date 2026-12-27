// Compose & Send (the Viewer's): the draft, the last few texts sent, and whether a text can go now. Pure, and in memory
// only: what a person types to their Mac is never written down.

public struct ComposeTextState: Equatable, Sendable {
    /// Why nothing can be sent now.
    public enum DisabledReason: Equatable, Sendable {
        /// The Host doesn't take composed text (`DarkoFeatures.humanText` not in force).
        case unsupported
        /// The Mac is locked.
        case locked
        /// A password field has the Mac's keyboard.
        case secureField
        /// The input lease is paused, or the picture isn't live.
        case leasePaused
        /// Over `DarkoHumanTextSend.maxTextBytes`.
        case tooLong
    }

    /// What the Mac and the link allow, as the session has it.
    public struct Conditions: Equatable, Sendable {
        public var supported: Bool
        public var macLocked: Bool
        public var secureField: Bool
        public var inputOpen: Bool

        public init(supported: Bool, macLocked: Bool, secureField: Bool, inputOpen: Bool) {
            self.supported = supported
            self.macLocked = macLocked
            self.secureField = secureField
            self.inputOpen = inputOpen
        }
    }

    public static let maxHistory = 5

    public var draft = ""
    /// The last texts sent, the latest first, each once.
    public private(set) var history: [String] = []
    /// The last text sent and not yet answered.
    private var pending: DarkoHumanTextSend?
    /// What dictation last put at the draft's end and may still change.
    private var guess = ""
    /// Why the last text wasn't typed (nil: it was, or it isn't answered).
    public private(set) var failure: DarkoHumanTextStatus?

    public init() {}

    public func disabledReason(_ c: Conditions) -> DisabledReason? {
        if !c.supported { return .unsupported }
        // The lock screen's own password field reads as a secure one: the lock says more.
        if c.macLocked { return .locked }
        if c.secureField { return .secureField }
        if !c.inputOpen { return .leasePaused }
        return draft.utf8.count > DarkoHumanTextSend.maxTextBytes ? .tooLong : nil
    }

    /// What Send sends for `text` (the draft, or one of `history` again): the text, or Return alone for an empty one.
    public static func message(_ text: String, seq: UInt16) -> DarkoHumanTextSend? {
        DarkoHumanTextSend(seq: seq, text: text, pressReturn: text.isEmpty)
    }

    /// `message` went. Its text joins the history, and leaves the draft it came from.
    public mutating func sent(_ message: DarkoHumanTextSend) {
        pending = message
        failure = nil
        if message.text == draft { draft = "" }
        guess = ""
        guard !message.text.isEmpty else { return }
        history.removeAll { $0 == message.text }
        history.insert(message.text, at: 0)
        history = Array(history.prefix(Self.maxHistory))
    }

    /// Dictation's text for the phrase being said, in place of its last guess at it; `final`: it won't change again. A
    /// guess the person edited meanwhile is theirs: the rest of that phrase is left out.
    public mutating func dictated(_ text: String, final: Bool) {
        defer { if final { guess = "" } }
        guard draft.hasSuffix(guess) else { return }
        draft.removeLast(guess.count)
        let joins = draft.last.map { !$0.isWhitespace } == true && text.first.map { !$0.isWhitespace } == true
        guess = (joins ? " " : "") + text
        draft += guess
    }

    /// Keep the words already in the draft when this dictation ends.
    public mutating func endDictation() { guess = "" }

    /// The Mac's answer. A text it didn't type goes back into an empty draft, to send again.
    public mutating func answered(_ result: DarkoHumanTextResult) {
        guard let message = pending, message.seq == result.seq else { return }
        pending = nil
        guard result.status != .ok else { return }
        failure = result.status
        if draft.isEmpty { draft = message.text }
    }

    /// The session ended, or the app locked: nothing typed is kept.
    public mutating func clear() { self = ComposeTextState() }
}

/// Which hand the trackpad deck is for: the click buttons go under the other hand's thumb.
public enum DeckHandedness: Sendable, CaseIterable {
    /// Click buttons, then the trackpad.
    case rightHanded
    /// The trackpad, then the click buttons.
    case leftHanded

    public init(leftHanded: Bool) { self = leftHanded ? .leftHanded : .rightHanded }

    public var clicksFirst: Bool { self == .rightHanded }
}
