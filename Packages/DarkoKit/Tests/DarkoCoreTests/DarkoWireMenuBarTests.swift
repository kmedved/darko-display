import DarkoCore
import Foundation
import Testing

@Suite("Menu bar messages and MENU_TREE (bulk 0x20): their own rules")
struct DarkoWireMenuBarTests {
    // MARK: Requests

    /// Nine deep, the Apple menu, an empty title on a path, and a title over 255 bytes are refused.
    @Test func requestInitializer() {
        func request(_ path: [UInt16], _ title: String = "x") -> DarkoMenuBarRequest? {
            DarkoMenuBarRequest(token: 1, version: 1, path: path, title: title)
        }
        #expect(request(Array(1 ... 9)) == nil && request(Array(1 ... 8)) != nil)
        #expect(request([0]) == nil && request([0, 1]) == nil && request([1, 0]) != nil) // only path[0]
        #expect(request([1], "") == nil && request([], "") != nil)
        #expect(request([1], String(repeating: "a", count: 256)) == nil)
        #expect(request([1], String(repeating: "a", count: 255)) != nil)
        #expect(request([1])?.isTopLevel == false && DarkoMenuBarRequest.topLevel(token: 1).isTopLevel)
        #expect(DarkoMenuBarRequest.topLevel(token: 1, flags: DarkoMenuRequestFlags(rawValue: 0xFE)).flags
                == .unsubscribe)
    }

    // MARK: Trees

    @Test func treeAndItemFlags() throws {
        let items = [DarkoMenuBarItem(index: 0, flags: .submenu, title: "Font"), .separator(index: 1),
                     DarkoMenuBarItem(index: 2, flags: .disabled, title: "Italic")]
        #expect(items.map(\.isSeparator) == [false, true, false])
        #expect(items.map(\.isEnabled) == [true, true, false])
        #expect(items.map(\.hasSubmenu) == [true, false, false])
        let menu = try #require(DarkoMenuBarTree(token: 1, version: 1, appPID: 1, path: [2], items: items))
        #expect(menu.kind == .menu && DarkoMenuBarTree(token: 1, version: 1, appPID: 1)?.kind == .top)
        // Unknown bits of the tree's and an item's flags are dropped.
        guard case let .control(payload)? = menu.route() else {
            Issue.record("a small tree goes inline")
            return
        }
        var flagged = payload
        flagged[12] = 0xFF
        flagged[25] = 0xF8
        let masked = try #require(DarkoMenuBarTree.decode(body: Data(flagged)))
        #expect(masked.flags == .known && masked.items[0].flags.isEmpty)
    }

    @Test func treeRefusals() throws {
        func header(kind: UInt8 = 1, status: UInt8 = 0, path: [UInt8] = [1, 1, 0]) -> [UInt8] {
            [1, 0, 1, 0, 0, 0, 1, 0, 0, 0, kind, status, 0] + path + [0, 0, 0, 0, 0]
        }
        let item = [0x01, 0x00, 0x00, 0x00] + str8("Item") + [0x00]
        func body(_ h: [UInt8], count: Int, item it: [UInt8]? = nil) -> Data {
            Data(h + [UInt8(count & 0xFF), UInt8(count >> 8)]
                + (0 ..< count).flatMap { _ in it ?? item })
        }
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1)) != nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 500)) != nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 501)) == nil) // count 501
        #expect(DarkoMenuBarTree.decode(body: body(header(kind: 0, path: [0]), count: 32)) != nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(kind: 0, path: [0]), count: 33)) == nil) // top over 32
        // A top level listing the Apple menu (index 0).
        let apple = [0x00, 0x00, 0x04, 0x00] + str8("Apple") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(kind: 0, path: [0]), count: 1, item: apple)) == nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: apple)) != nil) // index 0 in a menu
        // pathLen 9; the Apple menu; kind and path disagreeing; unknown kind and status.
        let nine: [UInt8] = [9] + (0 ..< 9).flatMap { _ in [UInt8(1), 0] }
        #expect(DarkoMenuBarTree.decode(body: body(header(path: nine), count: 0)) == nil)
        let eight: [UInt8] = [8] + (0 ..< 8).flatMap { _ in [UInt8(1), 0] }
        #expect(DarkoMenuBarTree.decode(body: body(header(path: eight), count: 0)) != nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(path: [1, 0, 0]), count: 0)) == nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(kind: 0), count: 0)) == nil) // top with a path
        #expect(DarkoMenuBarTree.decode(body: body(header(kind: 1, path: [0]), count: 0)) == nil) // menu, no path
        #expect(DarkoMenuBarTree.decode(body: body(header(kind: 2), count: 0)) == nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(status: 11), count: 0)) != nil)
        #expect(DarkoMenuBarTree.decode(body: body(header(status: 12), count: 0)) == nil) // unknown status
        // Items: a 256-byte title, bad UTF-8, a mark of two characters or over 4 bytes, a key over 32 bytes, a
        // separator with text.
        let long = [0x01, 0x00, 0x00, 0x00, 0xFF] + bytes(0x61, 255) + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: long)) != nil)
        let tooLong = [0x01, 0x00, 0x00, 0x00, 0x00] + bytes(0x61, 256) + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: tooLong)) == nil)
        for bad: [UInt8] in [[0xC3, 0x28], [0x80], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xFF]] {
            let it = [0x01, 0x00, 0x00, 0x00, UInt8(bad.count)] + bad + [0x00]
            #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: it)) == nil, "\(bad)")
        }
        let twoMarks = [0x01, 0x00, 0x00] + str8("ab") + str8("X") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: twoMarks)) == nil)
        let combining = [0x01, 0x00, 0x00] + str8("e\u{301}") + str8("X") + [0x00] // one character
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: combining)) != nil)
        let wideMark = [0x01, 0x00, 0x00, 0x05] + bytes(0x61, 5) + str8("X") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: wideMark)) == nil)
        let longKey = [0x01, 0x00, 0x00, 0x00] + str8("X") + [33] + bytes(0x61, 33)
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: longKey)) == nil)
        let sep = [0x01, 0x00, 0x01, 0x00] + str8("X") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: sep)) == nil)
        let bareSep: [UInt8] = [0x01, 0x00, 0x01, 0x00, 0x00, 0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: bareSep))?.items.first?.isSeparator
                == true)
        // Header strings over their caps (app 65 bytes, then empty bundle ID and note, no items).
        let h = Array(header().dropLast(3))
        #expect(DarkoMenuBarTree.decode(body: Data(h + [64] + bytes(0x61, 64) + [0, 0, 0, 0]))
                != nil)
        #expect(DarkoMenuBarTree.decode(body: Data(h + [65] + bytes(0x61, 65) + [0, 0, 0, 0]))
                == nil)
        // Short: a count promising more items than follow.
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 2).dropLast(3)) == nil)
        #expect(DarkoMenuBarTree.decode(body: Data(header())) == nil) // no count
    }

    @Test func treeInitializer() throws {
        // Path and count bounds.
        #expect(DarkoMenuBarTree(token: 1, version: 1, appPID: 1, path: Array(1 ... 9)) == nil)
        #expect(DarkoMenuBarTree(token: 1, version: 1, appPID: 1, path: [0]) == nil)
        let item = DarkoMenuBarItem(index: 1, title: "x")
        #expect(DarkoMenuBarTree(token: 1, version: 1, appPID: 1, path: [1],
                                 items: Array(repeating: item, count: 501)) == nil)
        #expect(DarkoMenuBarTree(token: 1, version: 1, appPID: 1, items: Array(repeating: item, count: 33)) == nil)
        #expect(DarkoMenuBarTree(token: 1, version: 1, appPID: 1,
                                 items: [DarkoMenuBarItem(index: 0, title: "Apple")]) == nil)
        // Strings are cut at a character boundary.
        let t = try #require(DarkoMenuBarTree(token: 1, version: 1, appPID: 1,
                                              app: String(repeating: "é", count: 40),
                                              bundleID: String(repeating: "b", count: 200),
                                              note: String(repeating: "n", count: 300)))
        #expect(t.app.utf8.count == 64 && t.app.count == 32)
        #expect(t.bundleID.utf8.count == 128 && t.note.utf8.count == 255)
        // Items: the mark keeps its first character within 4 bytes; a separator's strings are emptied.
        #expect(DarkoMenuBarItem(index: 1, mark: "✓✓").mark == "✓")
        #expect(DarkoMenuBarItem(index: 1, mark: "👨‍👩‍👧").mark.isEmpty)
        #expect(DarkoMenuBarItem(index: 1, title: String(repeating: "é", count: 200)).title.utf8.count == 254)
        #expect(DarkoMenuBarItem(index: 1, key: String(repeating: "⌘", count: 20)).key.utf8.count == 30)
        let sep = DarkoMenuBarItem(index: 4, flags: [.separator, .disabled], mark: "✓", title: "t", key: "k")
        #expect(sep.isSeparator && sep.mark.isEmpty && sep.title.isEmpty && sep.key.isEmpty && sep.encodedLength == 6)
        #expect(DarkoMenuBarItem(index: 1, flags: DarkoMenuItemFlags(rawValue: 0xFF)).flags == .known)
        // A refusal echoes the request.
        let request = try #require(DarkoMenuBarRequest(token: 9, version: 4, path: [3, 1], title: "Recent"))
        let refusal = DarkoMenuBarTree.answer(to: request, status: .notOffered)
        #expect(refusal.token == 9 && refusal.version == 4 && refusal.path == [3, 1] && refusal.kind == .menu)
        #expect(refusal.items.isEmpty && refusal.status == .notOffered)
        #expect(DarkoMenuBarTree.answer(to: .topLevel(token: 2), status: .notTrusted).kind == .top)
    }

    // MARK: Inline or bulk

    /// A menu tree whose payload is exactly `bytes` long (at least 23 + 206).
    static func tree(payloadBytes bytes: Int) throws -> DarkoMenuBarTree {
        let base = DarkoMenuBarTree.fixedLength + 2 // path [1]
        let item = DarkoMenuBarItem(index: 1, title: String(repeating: "t", count: 200))
        let n = (bytes - base) / item.encodedLength
        let pad = bytes - base - n * item.encodedLength
        let t = try #require(DarkoMenuBarTree(token: 1, version: 1, appPID: 1, path: [1],
                                              note: String(repeating: "n", count: pad),
                                              items: Array(repeating: item, count: n)))
        #expect(t.encodedLength == bytes)
        return t
    }

    @Test(arguments: [(8190, true), (8191, true), (8192, false), (8193, false)])
    func inlineBulkBoundary(payloadBytes: Int, inline: Bool) throws {
        // DARKO_EXT bodies (sub + payload) of 8191, 8192, 8193 and 8194 bytes.
        #expect(DarkoMenuWire.channel(forPayloadCount: payloadBytes) == (inline ? .control : .bulk))
        let t = try Self.tree(payloadBytes: payloadBytes)
        switch try #require(t.route()) {
        case let .control(payload):
            #expect(inline && payload.count == payloadBytes)
            #expect(DarkoExtMessage.decode([0x61] + payload) == .menuBarTree(t))
        case let .bulk(tlv):
            #expect(!inline)
            #expect(Array(tlv.prefix(3)) == [0x20, UInt8(0x80 | payloadBytes & 0x7F), UInt8(payloadBytes >> 7)])
            var deframer = DarkoStreamDeframer()
            deframer.append(tlv)
            let next = deframer.next()
            let frame = try #require(next)
            #expect(frame.type == DarkoStreamType.menuTree.rawValue && frame.body.count == payloadBytes)
            #expect(DarkoMenuBarTree.decode(body: frame.body) == t)
        }
    }

    // MARK: The 60 KiB budget

    @Test func byteBudgetTruncatesAndCountsTheRest() throws {
        // The worst case: 500 items of 255-byte titles and 32-byte keys (about 150 KB).
        let items = (0 ..< 500).map { i in
            DarkoMenuBarItem(index: UInt16(i), mark: "✓", title: String(repeating: "x", count: 255),
                             key: String(repeating: "k", count: 32))
        }
        #expect(items[0].encodedLength == 296)
        let t = try #require(DarkoMenuBarTree.fitting(
            token: 3, version: 8, appPID: 77, path: Array(1 ... 8), more: 10,
            app: String(repeating: "a", count: 64), bundleID: String(repeating: "b", count: 128),
            note: String(repeating: "n", count: 255), items: items))
        let header = 21 + 16 + 64 + 128 + 255
        let kept = (DarkoMenuWire.maxTreePayloadBytes - header) / 296
        #expect(t.items.count == kept && t.items.count == 205)
        #expect(t.encodedLength <= DarkoMenuWire.maxTreePayloadBytes)
        #expect(t.encodedLength + 296 > DarkoMenuWire.maxTreePayloadBytes)
        #expect(t.flags.contains(.truncatedByBytes))
        #expect(Int(t.more) == 10 + 500 - kept)
        #expect(t.items.map(\.index) == (0 ..< UInt16(kept)).map { $0 })
        // It rides the bulk stream whole and comes back the same.
        guard case let .bulk(tlv)? = t.route() else {
            Issue.record("a 60 KiB tree must go bulk")
            return
        }
        var deframer = DarkoStreamDeframer()
        deframer.append(tlv)
        #expect(deframer.next().flatMap { DarkoMenuBarTree.decode(body: $0.body) } == t)
        // A tree that fits is untouched; the flag the caller set stays.
        let small = try #require(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1, flags: .stale, path: [1],
                                                          items: Array(items.prefix(10))))
        #expect(small.items.count == 10 && small.more == 0 && small.flags == .stale)
        // An exact fit is kept whole.
        let exact = try #require(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1, path: [1],
                                                          items: Array(items.prefix(3)), budget: 23 + 3 * 296))
        #expect(exact.items.count == 3 && !exact.flags.contains(.truncatedByBytes))
        let short = try #require(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1, path: [1],
                                                          items: Array(items.prefix(3)), budget: 23 + 3 * 296 - 1))
        #expect(short.items.count == 2 && short.more == 1 && short.flags.contains(.truncatedByBytes))
    }

    @Test func countCapsCountTheRest() throws {
        let item = DarkoMenuBarItem(index: 1, title: "Font")
        let menu = try #require(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1, path: [4, 2],
                                                         items: Array(repeating: item, count: 620)))
        #expect(menu.items.count == 500 && menu.more == 120 && !menu.flags.contains(.truncatedByBytes))
        #expect(DarkoMenuWire.channel(forPayloadCount: menu.encodedLength) == .control) // 500 × 10 B still inline
        let top = try #require(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1,
                                                        items: Array(repeating: item, count: 40)))
        #expect(top.items.count == 32 && top.more == 8)
        // `more` saturates.
        let full = try #require(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1, path: [1], more: 65_500,
                                                         items: Array(repeating: item, count: 600)))
        #expect(full.more == UInt16.max)
        // Bad paths and an Apple-menu top-level item are still refused.
        #expect(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1, path: [0]) == nil)
        #expect(DarkoMenuBarTree.fitting(token: 1, version: 1, appPID: 1,
                                         items: [DarkoMenuBarItem(index: 0, title: "Apple")]) == nil)
    }

    // MARK: Invokes and results

    /// An older Viewer's invoke ends at the title: it decodes unstamped (`0, 0`), and so does one whose tail is shorter
    /// than the stamp's 8 bytes (those bytes are trailing, ignored).
    @Test func invokeLegacyPayloadDecodesUnstamped() throws {
        let legacy = WireVectors.legacyInvoke
        let want = try #require(DarkoMenuBarInvoke(token: 0x0102, version: 0x0304_0506, appPID: 0x0708, path: [3, 4],
                                                   title: "Save"))
        #expect(want.leaseGeneration == 0 && want.leaseToken == 0)
        for tail: [UInt8] in [[], [0x05], [0x05, 0, 0, 0], [0x05, 0, 0, 0, 0x07, 0, 0]] {
            #expect(DarkoExtMessage.decode(legacy + tail) == .menuBarInvoke(want), "+\(tail.count) B")
        }
        // Eight bytes or more: the stamp.
        var stamped = want
        stamped.leaseGeneration = 5
        stamped.leaseToken = 7
        #expect(stamped != want, "the stamp is part of the invoke's identity")
        #expect(DarkoExtMessage.decode(legacy + [0x05, 0, 0, 0, 0x07, 0, 0, 0, 0xEE]) == .menuBarInvoke(stamped))
    }

    @Test func invokeInitializer() {
        func invoke(_ path: [UInt16], _ title: String = "x") -> DarkoMenuBarInvoke? {
            DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: path, title: title)
        }
        #expect(invoke([3]) == nil && invoke([]) == nil && invoke([0, 1]) == nil)
        #expect(invoke(Array(1 ... 9)) == nil && invoke(Array(1 ... 8)) != nil)
        #expect(invoke([1, 0], "") == nil && invoke([1, 0], String(repeating: "a", count: 256)) == nil)
    }

    @Test func results() throws {
        let invoke = try #require(DarkoMenuBarInvoke(token: 4, version: 5, appPID: 6, path: [1, 2], title: "Go"))
        #expect(DarkoMenuBarResult(answering: invoke, outcome: .notOffered, note: "slow")
                == DarkoMenuBarResult(token: 4, version: 5, outcome: .notOffered, note: "slow"))
        #expect(DarkoMenuOutcome.allCases.filter(\.pressedItem) == [.pressed, .pressedNoAnswer])
        #expect(DarkoMenuBarResult(token: 1, version: 1, outcome: .failed,
                                   note: String(repeating: "é", count: 200)).note.utf8.count == 254)
    }
}
