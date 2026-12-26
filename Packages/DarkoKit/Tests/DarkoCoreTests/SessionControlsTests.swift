import DarkoCore
import Foundation
import Testing

@Suite("Session controls: agents, apps and composed text on the wire")
struct DarkoWireSessionControlsTests {
    private static func apps(_ count: Int) throws -> [DarkoAppEntry] {
        try (0 ..< count).map { i in
            try #require(DarkoAppEntry(bundleID: "com.example.application-\(1000 + i)", name: "Application \(1000 + i)"))
        }
    }

    /// A Mac's usual few hundred apps don't fit inline: the list rides the bulk stream whole, the same payload.
    @Test func appListsGoInlineOrBulk() throws {
        let small = DarkoAppList(token: 7, apps: try Self.apps(20))
        guard case let .control(payload)? = small.route() else { return #expect(Bool(false), "20 apps go inline") }
        #expect(DarkoExtMessage.decode([DarkoAppList.sub] + payload) == .appList(small))

        let large = DarkoAppList(token: 8, apps: try Self.apps(400))
        #expect(large.apps.count == 400)
        guard case let .bulk(tlv)? = large.route() else { return #expect(Bool(false), "400 apps go bulk") }
        var deframer = DarkoStreamDeframer()
        deframer.append(tlv)
        let next = deframer.next()
        let frame = try #require(next)
        #expect(frame.type == 0x21 && frame.type == DarkoStreamType.appList.rawValue)
        #expect(DarkoAppList.decode(body: frame.body) == large)
        #expect(DarkoAppList.decode(body: frame.body.dropLast()) == nil, "cut short")
    }

    @Test func appListsStopAt60KiB() throws {
        let list = DarkoAppList(token: 1, apps: try Self.apps(3000))
        #expect(list.apps.count > 1000 && list.apps.count < 3000)
        guard case let .bulk(tlv)? = list.route() else { return #expect(Bool(false), "bulk") }
        #expect(tlv.count <= DarkoMenuWire.maxTreePayloadBytes + 4)
        #expect(tlv.count > DarkoMenuWire.maxTreePayloadBytes - 100, "filled")
    }

    /// A bundle ID is never cut short (it would name another app); names, labels and titles are.
    @Test func stringsAreBounded() {
        #expect(DarkoAppEntry(bundleID: "", name: "x") == nil)
        #expect(DarkoAppEntry(bundleID: String(repeating: "b", count: 129), name: "x") == nil)
        #expect(DarkoAppEntry(bundleID: "a", name: String(repeating: "é", count: 40))?.name.utf8.count == 64)
        #expect(DarkoAppLaunch(token: 1, shareWindow: true, bundleID: "") == nil)
        #expect(DarkoAppLaunch(token: 1, shareWindow: true, bundleID: String(repeating: "b", count: 129)) == nil)
        let status = DarkoAgentStatus(flags: [], label: String(repeating: "l", count: 99),
                                      reason: String(repeating: "é", count: 99))
        #expect(status.label.utf8.count == 64 && status.reason.utf8.count == 160)
        let result = DarkoAppLaunchResult(token: 1, status: .ok, windowID: 1, appName: String(repeating: "a", count: 99),
                                          windowTitle: String(repeating: "t", count: 199))
        #expect(result.appName.utf8.count == 64 && result.windowTitle.utf8.count == 128)
    }

    @Test func typableText() throws {
        func typable(_ text: String, pressReturn: Bool = false) throws -> Bool {
            try #require(DarkoHumanTextSend(seq: 1, text: text, pressReturn: pressReturn)).isTypable
        }
        #expect(try typable("Dear all,\n\tHéllo 👋🏽\r\n"))
        #expect(try typable("", pressReturn: true), "an empty Send is Return")
        #expect(try !typable(""))
        for control in ["\u{0}", "\u{7}", "\u{8}", "\u{1B}[A", "\u{7F}", "\u{9B}"] {
            #expect(try !typable("a" + control), "U+\(String(control.unicodeScalars.first!.value, radix: 16))")
        }
        #expect(DarkoHumanTextSend(seq: 1, text: String(repeating: "é", count: 2048), pressReturn: false) != nil)
        #expect(DarkoHumanTextSend(seq: 1, text: String(repeating: "é", count: 2049), pressReturn: false) == nil)
    }
}

@Suite("Window picker and switcher")
struct WindowPickerTests {
    private typealias Window = WindowPickerState.Window
    private static let safari = Window(id: 1, app: "Safari", title: "Apple — Start")
    private static let notes = Window(id: 2, app: "Notes", title: "Safe combinations")
    private static let code = Window(id: 3, app: "Xcode", title: "Café.swift")

    private static func picker() -> WindowPickerState {
        var p = WindowPickerState()
        p.setWindows([safari, notes, code])
        p.setApps([("com.apple.TextEdit", "TextEdit"), ("com.apple.Safari", "Safari"), ("com.apple.Notes", "Notes")]
            .compactMap { DarkoAppEntry(bundleID: $0.0, name: $0.1) })
        return p
    }

    @Test func searchRanksAppsBeforeTitlesAndStartsBeforeMiddles() {
        var p = Self.picker()
        #expect(p.others == [Self.safari, Self.notes, Self.code] && p.launchable.isEmpty, "no query: the Mac's order")
        p.query = "saf"
        #expect(p.others == [Self.safari, Self.notes], "the app's name, then a title")
        #expect(p.launchable.map(\.name) == ["Safari"])
        p.query = "cafe XC"
        #expect(p.others == [Self.code], "every word, whatever its case and accents")
        p.query = "code"
        #expect(p.others == [Self.code], "inside a name")
        p.query = "apple"
        #expect(p.launchable.map(\.name) == ["Notes", "Safari", "TextEdit"], "by bundle ID, by name")
        p.query = "zzz"
        #expect(p.others.isEmpty && p.launchable.isEmpty)
        p.query = "  "
        #expect(p.others.count == 3 && p.launchable.isEmpty, "blank is no search")
    }

    @Test func anEmptyMacOffersEveryApp() {
        var p = Self.picker()
        p.setWindows([])
        #expect(p.launchable.map(\.name) == ["Notes", "Safari", "TextEdit"])
    }

    @Test func recentsAreTheLatestFirstAndLeaveWithTheirWindow() {
        var p = Self.picker()
        p.used(Self.code)
        p.used(Self.safari)
        p.used(Self.code)
        #expect(p.recents == [Self.code, Self.safari] && p.others == [Self.notes], "each window once")
        p.query = "safari"
        #expect(p.recents == [Self.safari])
        p.query = ""
        // A launched app's window is used before any list has it.
        let new = Window(id: 9, app: "TextEdit", title: "Untitled")
        p.used(new)
        #expect(p.recents == [new, Self.code, Self.safari])
        p.setWindows([Self.notes, Self.safari])
        #expect(p.recents == [Self.safari] && p.recentIDs == [1] && p.others == [Self.notes])
    }

    /// The switcher behind a reference, so `#expect` can call what changes it.
    private final class Switch {
        var s = WindowSwitcher()
        init(_ open: [UInt32] = [], sharing id: UInt32? = nil) {
            _ = s.listed(open)
            if let id { s.adopt(id, pictureShown: true) }
        }
        func pick(_ id: UInt32) -> Bool { s.pick(id) }
        func listed(_ ids: [UInt32]) -> Bool { s.listed(ids) }
        func pictureReady() -> Bool { s.pictureReady() }
        var awaited: UInt32? { s.awaitingPictureForWindowID }
    }

    @Test func switcherCyclesInAStableOrder() {
        #expect(WindowSwitcher().neighbor(1) == nil)
        let w = Switch([10, 20, 30], sharing: 20)
        #expect(w.s.neighbor(1) == 30 && w.s.neighbor(-1) == 10)
        // The Mac lists the window just used first; the cycle doesn't move.
        #expect(!w.listed([20, 30, 40, 10]))
        #expect(w.s.order == [10, 20, 30, 40])
        w.s.adopt(40, pictureShown: true)
        #expect(w.s.neighbor(1) == 10 && w.s.neighbor(-1) == 30, "around the ends")
        #expect(!w.listed([40]))
        #expect(w.s.neighbor(1) == nil && w.s.neighbor(-1) == nil, "nowhere to go")
    }

    @Test func switcherWaitsForThePickedWindowsPicture() {
        let w = Switch([1, 2, 3], sharing: 1)
        #expect(!w.pick(1), "already shared")
        #expect(!w.pick(7), "not open")
        #expect(w.awaited == nil)
        #expect(w.pick(2))
        #expect(w.awaited == 2 && w.s.currentID == 2)
        #expect(!w.pictureReady(), "a last picture of window 1")
        // Queue 3 while the Mac is still getting 2 ready.
        #expect(!w.pick(3))
        w.s.canvasChanged()
        #expect(w.pictureReady())
        #expect(w.s.confirmedID == 2)
        let queued = w.s.takeQueuedPick()
        #expect(queued == 3)
        #expect(w.pick(3))
        #expect(w.awaited == 3)
        w.s.canvasChanged()
        #expect(w.pictureReady())
        #expect(w.awaited == nil && w.s.currentID == 3)
        #expect(!w.pictureReady(), "nothing awaited")
    }

    @Test func switcherGoesBackWhenThePickedWindowHasClosed() {
        let w = Switch([1, 2, 3], sharing: 1)
        #expect(w.pick(2))
        w.s.canvasChanged()
        #expect(w.pictureReady())
        #expect(w.pick(3))
        #expect(w.listed([1, 2]))
        #expect(w.s.currentID == 2 && w.s.confirmedID == 2 && w.awaited == nil && w.s.order == [1, 2])
    }

    @Test func switcherAdoptsALaunchedWindowAndStops() {
        let w = Switch()
        w.s.adopt(5, pictureShown: false)
        #expect(w.s.order == [5] && w.awaited == 5)
        #expect(w.pictureReady())
        #expect(!w.listed([5, 6]))
        #expect(w.pick(6))
        w.s.stopped()
        #expect(w.s.currentID == nil && w.awaited == nil && w.s.order == [5, 6])
    }
}

@Suite("Compose & Send")
struct ComposeTextTests {
    private static let open = ComposeTextState.Conditions(supported: true, macLocked: false, secureField: false,
                                                          inputOpen: true)

    private static func send(_ text: String, seq: UInt16 = 1, in state: inout ComposeTextState) {
        state.sent(ComposeTextState.message(text, seq: seq)!)
    }

    @Test func anEmptySendIsReturn() throws {
        let empty = try #require(ComposeTextState.message("", seq: 4))
        #expect(empty.pressReturn && empty.text.isEmpty && empty.seq == 4 && empty.isTypable)
        let text = try #require(ComposeTextState.message("hi", seq: 5))
        #expect(!text.pressReturn && text.text == "hi")
        #expect(ComposeTextState.message(String(repeating: "x", count: 4097), seq: 6) == nil)
    }

    @Test func sendingClearsTheDraftAndKeepsTheLastFive() {
        var s = ComposeTextState()
        for i in 1 ... 7 {
            s.draft = "text \(i)"
            Self.send(s.draft, in: &s)
            #expect(s.draft.isEmpty)
        }
        #expect(s.history == ["text 7", "text 6", "text 5", "text 4", "text 3"])
        Self.send("", in: &s)
        #expect(s.history.count == 5 && s.history.first == "text 7", "Return is no text")
        // One of them again: first now, still once, and a draft being written stays.
        s.draft = "half a thou"
        Self.send("text 5", in: &s)
        #expect(s.history == ["text 5", "text 7", "text 6", "text 4", "text 3"] && s.draft == "half a thou")
    }

    @Test func aTextTheMacDidNotTypeComesBack() {
        var s = ComposeTextState()
        s.draft = "hello"
        Self.send(s.draft, seq: 2, in: &s)
        s.answered(DarkoHumanTextResult(seq: 1, status: .late))
        #expect(s.draft.isEmpty && s.failure == nil, "another send's answer")
        s.answered(DarkoHumanTextResult(seq: 2, status: .secureField))
        #expect(s.draft == "hello" && s.failure == .secureField)
        Self.send(s.draft, seq: 3, in: &s)
        #expect(s.failure == nil)
        s.draft = "next"
        s.answered(DarkoHumanTextResult(seq: 3, status: .late))
        #expect(s.draft == "next" && s.failure == .late, "never over a new draft")
        Self.send(s.draft, seq: 4, in: &s)
        s.answered(DarkoHumanTextResult(seq: 4, status: .ok))
        #expect(s.draft.isEmpty && s.failure == nil)
    }

    @Test func dictationReplacesItsOwnGuessesOnly() {
        var s = ComposeTextState()
        s.draft = "Dear all,"
        s.dictated("see", final: false)
        #expect(s.draft == "Dear all, see")
        s.dictated("the meeting", final: false)
        s.dictated("The meeting is", final: true)
        #expect(s.draft == "Dear all, The meeting is")
        s.dictated(" at", final: false)
        s.dictated(" at ten.", final: true)
        #expect(s.draft == "Dear all, The meeting is at ten.", "a phrase with its own space")
        // The person fixes a guess: it stays as they left it, and the next phrase follows it.
        s.dictated("Buy", final: false)
        s.draft = "Dear all, bye"
        s.dictated("Bye now", final: false)
        s.dictated("Bye now", final: true)
        #expect(s.draft == "Dear all, bye")
        s.dictated("Kim", final: false)
        #expect(s.draft == "Dear all, bye Kim")
        s.endDictation()
        s.dictated("see you", final: true)
        #expect(s.draft == "Dear all, bye Kim see you")
        Self.send(s.draft, in: &s)
        #expect(s.draft.isEmpty)
    }

    @Test func whyNothingCanBeSent() {
        var s = ComposeTextState()
        #expect(s.disabledReason(Self.open) == nil)
        var c = Self.open
        c.inputOpen = false
        #expect(s.disabledReason(c) == .leasePaused)
        c.secureField = true
        #expect(s.disabledReason(c) == .secureField)
        c.macLocked = true
        #expect(s.disabledReason(c) == .locked)
        c.supported = false
        #expect(s.disabledReason(c) == .unsupported)
        s.draft = String(repeating: "x", count: 4097)
        #expect(s.disabledReason(Self.open) == .tooLong)
    }

    @Test func nothingIsKeptPastTheSession() {
        var s = ComposeTextState()
        Self.send("secret plan", in: &s)
        s.draft = "more"
        s.clear()
        #expect(s == ComposeTextState() && s.draft.isEmpty && s.history.isEmpty)
        s.answered(DarkoHumanTextResult(seq: 1, status: .late))
        #expect(s.draft.isEmpty, "a late answer brings nothing back")
    }

    @Test func handedness() {
        #expect(DeckHandedness(leftHanded: false) == .rightHanded && DeckHandedness.rightHanded.clicksFirst)
        #expect(DeckHandedness(leftHanded: true) == .leftHanded && !DeckHandedness.leftHanded.clicksFirst)
    }
}
