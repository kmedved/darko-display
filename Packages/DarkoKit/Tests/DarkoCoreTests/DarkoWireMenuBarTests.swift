import DarkoCore
import Foundation
import Testing

@Suite("DARKO_EXT M3 menu bar (0x60–0x63) and MENU_TREE (bulk 0x20)")
struct DarkoWireMenuBarTests {
    static func utf8(_ s: String) -> [UInt8] { Array(s.utf8) }
    static func str8(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + utf8(s) }

    // MARK: Numbers

    @Test func claimedNumbersAndFeatures() {
        #expect(DarkoWire.Sub.menuBarRequest == 0x60 && DarkoWire.Sub.menuBarTree == 0x61
                && DarkoWire.Sub.menuBarInvoke == 0x62 && DarkoWire.Sub.menuBarResult == 0x63)
        #expect(DarkoWire.Sub.curtainSet == 0x70 && DarkoWire.Sub.curtainState == 0x71)
        #expect(DarkoWire.Sub.reserved.contains(0x60) && DarkoWire.Sub.reserved.contains(0x71))
        #expect(DarkoFeatures.menuBar.rawValue == 1 << 6 && DarkoFeatures.privacyCurtain.rawValue == 1 << 7)
        #expect(DarkoFeatures.all.rawValue == 0x1FF)
        #expect(DarkoFeatures.all.contains([.menuBar, .privacyCurtain]))
        // An M2 peer (0x3F) keeps both off.
        let m2 = DarkoFeatures(rawValue: 0x3F)
        #expect(DarkoFeatures.all.intersection(m2) == m2)
        #expect(!DarkoFeatures.all.intersection(m2).contains(.menuBar))
        #expect(!DarkoFeatures.all.intersection(m2).contains(.privacyCurtain))
        #expect(DarkoStreamType.menuTree.rawValue == 0x20)
        #expect(DarkoMenuWire.inlineLimit == 8192 && DarkoMenuWire.maxTreePayloadBytes == 61_440)
        #expect(DarkoMenuWire.maxTreePayloadBytes < DarkoStream.maxBodyLength)
        #expect(DarkoMenuWire.answerTimeout == 4)
        #expect(DarkoMenuBarTree.fixedLength == 21)
    }

    // MARK: 0x60 MENUBAR_REQUEST

    @Test func requestBytes() throws {
        let top = DarkoExtMessage.menuBarRequest(DarkoMenuBarRequest.topLevel(token: 0x0102))
        #expect(top.encodeBody() == [0x60, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        #expect(top.encodeTLV() == [0xDA, 0x0A, 0x60, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        #expect(DarkoWire.decodeControlTLV(top.encodeTLV()) == top)

        let r = try #require(DarkoMenuBarRequest(token: 7, flags: [], version: 0x0304_0506, path: [3, 0x0102],
                                                 title: "File"))
        let m = DarkoExtMessage.menuBarRequest(r)
        #expect(m.encodeBody() == [0x60, 0x07, 0x00, 0x00, 0x06, 0x05, 0x04, 0x03, 0x02, 0x03, 0x00, 0x02, 0x01]
                + Self.str8("File"))
        #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
        #expect(!r.isTopLevel && DarkoMenuBarRequest.topLevel(token: 1).isTopLevel)
        // Unsubscribe; unknown flag bits are dropped.
        let off = try #require(DarkoMenuBarRequest(token: 1, flags: DarkoMenuRequestFlags(rawValue: 0xFE), version: 0,
                                                   path: [], title: ""))
        #expect(off.flags == .unsubscribe)
        #expect(DarkoExtMessage.decode(body: [0x60, 1, 0, 0xFF, 0, 0, 0, 0, 0, 0]) ==
                .menuBarRequest(DarkoMenuBarRequest.topLevel(token: 1, flags: .known)))
    }

    @Test func requestRefusals() {
        // pathLen 9, the Apple menu, an empty title on a path, a title over 255 bytes.
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: Array(1 ... 9), title: "x") == nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: Array(1 ... 8), title: "x") != nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [0], title: "x") == nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [0, 1], title: "x") == nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [1, 0], title: "x") != nil) // only path[0]
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [1], title: "") == nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [], title: "") != nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [1],
                                    title: String(repeating: "a", count: 256)) == nil)
        #expect(DarkoMenuBarRequest(token: 1, version: 1, path: [1],
                                    title: String(repeating: "a", count: 255)) != nil)

        let head: [UInt8] = [0x60, 1, 0, 0, 1, 0, 0, 0]
        #expect(DarkoExtMessage.decode(body: head + [9] + [UInt8](repeating: 1, count: 18) + Self.str8("x")) == nil)
        #expect(DarkoExtMessage.decode(body: head + [1, 0, 0] + Self.str8("x")) == nil) // Apple menu
        #expect(DarkoExtMessage.decode(body: head + [1, 2, 0] + [0]) == nil) // empty title on a path
        #expect(DarkoExtMessage.decode(body: head + [1, 2, 0] + [255] + [UInt8](repeating: 0x61, count: 255)) != nil)
        #expect(DarkoExtMessage.decode(body: head + [1, 2, 0] + [255] + [UInt8](repeating: 0x61, count: 254)) == nil)
        #expect(DarkoExtMessage.decode(body: head + [1, 2, 0] + [2, 0xC3, 0x28]) == nil) // bad UTF-8
        #expect(DarkoExtMessage.decode(body: head + [1, 2]) == nil) // short path
        #expect(DarkoExtMessage.decode(body: head + [0]) == nil) // no title byte
        // Trailing bytes are a newer peer's fields: ignored.
        #expect(DarkoExtMessage.decode(body: head + [0, 0, 0xEE, 0xEE]) ==
                .menuBarRequest(DarkoMenuBarRequest(token: 1, version: 1, path: [], title: "")!))
    }

    // MARK: 0x61 MENUBAR_TREE

    @Test func topLevelTreeBytes() throws {
        let tree = try #require(DarkoMenuBarTree(
            token: 0, version: 0x0A0B_0C0D, appPID: 0x1234, status: .ok, flags: .stale, app: "Xcode",
            bundleID: "com.apple.dt.Xcode",
            items: [DarkoMenuBarItem(index: 1, flags: .submenu, title: "File"),
                    DarkoMenuBarItem(index: 2, flags: .submenu, title: "Edit")]))
        #expect(tree.kind == .top)
        let payload = tree.encodePayload()
        let expected: [UInt8] = [0x00, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x34, 0x12, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
                                 0x00, 0x00] + Self.str8("Xcode") + Self.str8("com.apple.dt.Xcode") + [0x00, 0x02, 0x00]
            + [0x01, 0x00, 0x04, 0x00] + Self.str8("File") + [0x00]
            + [0x02, 0x00, 0x04, 0x00] + Self.str8("Edit") + [0x00]
        #expect(payload == expected)
        #expect(payload.count == tree.encodedLength)
        let m = DarkoExtMessage.menuBarTree(tree)
        #expect(m.encodeBody() == [0x61] + expected)
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(DarkoMenuBarTree.decode(body: Data(expected)) == tree)
        #expect(tree.route() == .control(payload: expected))
    }

    @Test func menuTreeBytes() throws {
        let tree = try #require(DarkoMenuBarTree(
            token: 5, version: 1, appPID: -1, path: [2], more: 3,
            items: [DarkoMenuBarItem(index: 0, mark: "✓", title: "Bold", key: "⌘B"),
                    .separator(index: 1),
                    DarkoMenuBarItem(index: 2, flags: .disabled, title: "Italic", key: "⌘I")]))
        #expect(tree.kind == .menu)
        let expected: [UInt8] = [0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x00, 0x00,
                                 0x01, 0x02, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00]
            + [0x00, 0x00, 0x00, 0x03, 0xE2, 0x9C, 0x93] + Self.str8("Bold") + [0x04, 0xE2, 0x8C, 0x98, 0x42]
            + [0x01, 0x00, 0x01, 0x00, 0x00, 0x00]
            + [0x02, 0x00, 0x02, 0x00] + Self.str8("Italic") + [0x04, 0xE2, 0x8C, 0x98, 0x49]
        #expect(tree.encodePayload() == expected)
        let back = try #require(DarkoMenuBarTree.decode(body: Data(expected)))
        #expect(back == tree && back.appPID == -1 && back.more == 3)
        #expect(back.items.map(\.isSeparator) == [false, true, false])
        #expect(back.items.map(\.isEnabled) == [true, true, false])
        #expect(back.items[0].mark == "✓" && back.items[0].key == "⌘B" && !back.items[0].hasSubmenu)
        // Trailing bytes are ignored; unknown flag bits dropped.
        #expect(DarkoMenuBarTree.decode(body: Data(expected + [0xAB, 0xCD])) == tree)
        var flagged = expected
        flagged[12] = 0xFF // tree flags
        flagged[25] = 0xF8 // first item's flags: no known bit set
        let masked = try #require(DarkoMenuBarTree.decode(body: Data(flagged)))
        #expect(masked.flags == .known && masked.items[0].flags.isEmpty)
    }

    @Test func treeRefusals() throws {
        func header(kind: UInt8 = 1, status: UInt8 = 0, path: [UInt8] = [1, 1, 0]) -> [UInt8] {
            [1, 0, 1, 0, 0, 0, 1, 0, 0, 0, kind, status, 0] + path + [0, 0, 0, 0, 0]
        }
        let item = [0x01, 0x00, 0x00, 0x00] + Self.str8("Item") + [0x00]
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
        let apple = [0x00, 0x00, 0x04, 0x00] + Self.str8("Apple") + [0x00]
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
        let long = [0x01, 0x00, 0x00, 0x00, 0xFF] + [UInt8](repeating: 0x61, count: 255) + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: long)) != nil)
        let tooLong = [0x01, 0x00, 0x00, 0x00, 0x00] + [UInt8](repeating: 0x61, count: 256) + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: tooLong)) == nil)
        for bad: [UInt8] in [[0xC3, 0x28], [0x80], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xFF]] {
            let it = [0x01, 0x00, 0x00, 0x00, UInt8(bad.count)] + bad + [0x00]
            #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: it)) == nil, "\(bad)")
        }
        let twoMarks = [0x01, 0x00, 0x00] + Self.str8("ab") + Self.str8("X") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: twoMarks)) == nil)
        let combining = [0x01, 0x00, 0x00] + Self.str8("e\u{301}") + Self.str8("X") + [0x00] // one character
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: combining)) != nil)
        let wideMark = [0x01, 0x00, 0x00, 0x05] + [UInt8](repeating: 0x61, count: 5) + Self.str8("X") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: wideMark)) == nil)
        let longKey = [0x01, 0x00, 0x00, 0x00] + Self.str8("X") + [33] + [UInt8](repeating: 0x61, count: 33)
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: longKey)) == nil)
        let sep = [0x01, 0x00, 0x01, 0x00] + Self.str8("X") + [0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: sep)) == nil)
        let bareSep: [UInt8] = [0x01, 0x00, 0x01, 0x00, 0x00, 0x00]
        #expect(DarkoMenuBarTree.decode(body: body(header(), count: 1, item: bareSep))?.items.first?.isSeparator
                == true)
        // Header strings over their caps (app 65 bytes, then empty bundle ID and note, no items).
        let h = Array(header().dropLast(3))
        #expect(DarkoMenuBarTree.decode(body: Data(h + [64] + [UInt8](repeating: 0x61, count: 64) + [0, 0, 0, 0]))
                != nil)
        #expect(DarkoMenuBarTree.decode(body: Data(h + [65] + [UInt8](repeating: 0x61, count: 65) + [0, 0, 0, 0]))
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
        #expect(DarkoMenuBarTree.decode(body: Data(t.encodePayload())) == t)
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
        #expect(t.encodedLength == bytes && t.encodePayload().count == bytes)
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
            #expect(DarkoExtMessage.menuBarTree(t).encodeBody().count == payloadBytes + 1)
            #expect(DarkoExtMessage.decode(body: [0x61] + payload) == .menuBarTree(t))
        case let .bulk(tlv):
            #expect(!inline)
            #expect(tlv == t.encodeTLV())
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

    // MARK: 0x62 MENUBAR_INVOKE

    @Test func invokeBytes() throws {
        let inv = try #require(DarkoMenuBarInvoke(token: 0x0102, version: 0x0304_0506, appPID: 0x0708, path: [3, 4],
                                                  title: "Save"))
        #expect(inv.leaseGeneration == 0 && inv.leaseToken == 0 && !inv.isLeaseStamped)
        let m = DarkoExtMessage.menuBarInvoke(inv)
        #expect(m.encodeBody() == [0x62, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x08, 0x07, 0x00, 0x00, 0x02, 0x03, 0x00,
                                   0x04, 0x00] + Self.str8("Save") + [0, 0, 0, 0, 0, 0, 0, 0])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(DarkoExtMessage.decode(body: m.encodeBody() + [0x99]) == m) // trailing bytes ignored
    }

    /// The lease stamp trails the title: `leaseGeneration u32 · leaseToken u32`, little-endian.
    @Test func invokeLeaseStampBytes() throws {
        let inv = try #require(DarkoMenuBarInvoke(token: 0x0102, version: 0x0304_0506, appPID: 0x0708, path: [3, 4],
                                                  title: "Save", leaseGeneration: 0x0000_0A0B,
                                                  leaseToken: 0x1122_3344))
        #expect(inv.isLeaseStamped)
        let m = DarkoExtMessage.menuBarInvoke(inv)
        #expect(m.encodeBody() == [0x62, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x08, 0x07, 0x00, 0x00, 0x02, 0x03, 0x00,
                                   0x04, 0x00] + Self.str8("Save") + [0x0B, 0x0A, 0x00, 0x00, 0x44, 0x33, 0x22, 0x11])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        guard case let .menuBarInvoke(back)? = DarkoExtMessage.decode(body: m.encodeBody()) else {
            Issue.record("a stamped invoke decodes")
            return
        }
        #expect(back.leaseGeneration == 0x0A0B && back.leaseToken == 0x1122_3344)
        #expect(DarkoExtMessage.decode(body: m.encodeBody() + [0x99, 0x98]) == m) // trailing bytes ignored
        var unstamped = back
        unstamped.leaseGeneration = 0
        unstamped.leaseToken = 0
        #expect(unstamped != back, "the stamp is part of the invoke's identity")
    }

    /// An older Viewer's invoke ends at the title: it decodes unstamped (`0, 0`), and so does one whose tail is shorter
    /// than the stamp's 8 bytes (those bytes are trailing, ignored).
    @Test func invokeLegacyPayloadDecodesUnstamped() throws {
        let legacy: [UInt8] = [0x62, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x08, 0x07, 0x00, 0x00, 0x02, 0x03, 0x00,
                               0x04, 0x00] + Self.str8("Save")
        let want = try #require(DarkoMenuBarInvoke(token: 0x0102, version: 0x0304_0506, appPID: 0x0708, path: [3, 4],
                                                   title: "Save"))
        for tail: [UInt8] in [[], [0x05], [0x05, 0, 0, 0], [0x05, 0, 0, 0, 0x07, 0, 0]] {
            guard case let .menuBarInvoke(inv)? = DarkoExtMessage.decode(body: legacy + tail) else {
                Issue.record("a legacy invoke (+\(tail.count) B) decodes")
                continue
            }
            #expect(inv == want, "+\(tail.count) B")
            #expect(inv.leaseGeneration == 0 && inv.leaseToken == 0 && !inv.isLeaseStamped)
        }
        // Eight bytes or more: the stamp.
        guard case let .menuBarInvoke(stamped)? = DarkoExtMessage.decode(body: legacy + [0x05, 0, 0, 0, 0x07, 0, 0, 0,
                                                                                          0xEE]) else {
            Issue.record("a stamped invoke decodes")
            return
        }
        #expect(stamped.leaseGeneration == 5 && stamped.leaseToken == 7)
    }

    @Test func invokeRefusals() {
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: [3], title: "x") == nil) // pathLen 1
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: [], title: "x") == nil)
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: [0, 1], title: "x") == nil) // Apple menu
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: Array(1 ... 9), title: "x") == nil)
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: Array(1 ... 8), title: "x") != nil)
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: [1, 0], title: "") == nil) // empty title
        #expect(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: [1, 0],
                                   title: String(repeating: "a", count: 256)) == nil)

        let head: [UInt8] = [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0]
        #expect(DarkoExtMessage.decode(body: head + [2, 1, 0, 0, 0] + Self.str8("x")) != nil)
        #expect(DarkoExtMessage.decode(body: head + [1, 1, 0] + Self.str8("x")) == nil) // pathLen 1
        #expect(DarkoExtMessage.decode(body: head + [0] + Self.str8("x")) == nil) // pathLen 0
        #expect(DarkoExtMessage.decode(body: head + [2, 0, 0, 1, 0] + Self.str8("x")) == nil) // path[0] == 0
        #expect(DarkoExtMessage.decode(body: head + [9] + [UInt8](repeating: 1, count: 18) + Self.str8("x")) == nil)
        #expect(DarkoExtMessage.decode(body: head + [2, 1, 0, 0, 0, 0]) == nil) // empty title
        #expect(DarkoExtMessage.decode(body: head + [2, 1, 0, 0, 0, 1, 0xFF]) == nil) // bad UTF-8
    }

    // MARK: 0x63 MENUBAR_RESULT

    @Test func resultBytes() throws {
        let r = DarkoExtMessage.menuBarResult(DarkoMenuBarResult(token: 0x0102, version: 7, outcome: .pressedNoAnswer))
        #expect(r.encodeBody() == [0x63, 0x02, 0x01, 0x07, 0x00, 0x00, 0x00, 0x01, 0x00])
        #expect(DarkoWire.decodeControlTLV(r.encodeTLV()) == r)
        let inv = try #require(DarkoMenuBarInvoke(token: 4, version: 5, appPID: 6, path: [1, 2], title: "Go"))
        let answer = DarkoMenuBarResult(answering: inv, outcome: .notOffered, note: "slow")
        #expect(DarkoExtMessage.menuBarResult(answer).encodeBody()
                == [0x63, 0x04, 0x00, 0x05, 0x00, 0x00, 0x00, 0x0C] + Self.str8("slow"))
        #expect(DarkoMenuOutcome.pressed.pressedItem && DarkoMenuOutcome.pressedNoAnswer.pressedItem)
        #expect(DarkoMenuOutcome.allCases.filter(\.pressedItem).count == 2)
        #expect(DarkoMenuBarResult(token: 1, version: 1, outcome: .failed,
                                   note: String(repeating: "é", count: 200)).note.utf8.count == 254)
        // Unknown outcome; note over 255 can't be said; bad UTF-8.
        #expect(DarkoExtMessage.decode(body: [0x63, 1, 0, 1, 0, 0, 0, 12, 0]) != nil)
        #expect(DarkoExtMessage.decode(body: [0x63, 1, 0, 1, 0, 0, 0, 13, 0]) == nil)
        #expect(DarkoExtMessage.decode(body: [0x63, 1, 0, 1, 0, 0, 0, 0, 2, 0xE2, 0x9C]) == nil)
        #expect(DarkoExtMessage.decode(body: [0x63, 1, 0, 1, 0, 0, 0, 0]) == nil) // no note byte
    }

    @Test func enumNumbers() {
        #expect(DarkoMenuStatus.allCases.map(\.rawValue) == Array(0 ... 11))
        #expect(DarkoMenuStatus.notOffered.rawValue == 11 && DarkoMenuStatus.locked.rawValue == 8)
        #expect(DarkoMenuOutcome.allCases.map(\.rawValue) == Array(0 ... 12))
        #expect(DarkoMenuOutcome.locked.rawValue == 9 && DarkoMenuOutcome.notOffered.rawValue == 12)
        #expect(DarkoMenuTreeFlags.truncatedByBytes.rawValue == 2 && DarkoMenuTreeFlags.stale.rawValue == 1)
        #expect(DarkoMenuItemFlags.known.rawValue == 0x07)
        #expect(DarkoMenuRequestFlags.known.rawValue == 0x03)
    }

    // MARK: Fuzz

    static let samples: [DarkoExtMessage] = [
        .menuBarRequest(.topLevel(token: 1)),
        .menuBarRequest(DarkoMenuBarRequest(token: 2, version: 9, path: [1, 2, 3], title: "Open Recent")!),
        .menuBarTree(DarkoMenuBarTree(token: 0, version: 1, appPID: 99, app: "Finder", bundleID: "com.apple.finder",
                                      items: [DarkoMenuBarItem(index: 1, flags: .submenu, title: "File")])!),
        .menuBarTree(DarkoMenuBarTree(token: 4, version: 2, appPID: 99, status: .ok, path: [2], more: 1,
                                      items: [DarkoMenuBarItem(index: 0, mark: "✓", title: "Bold", key: "⌘B"),
                                              .separator(index: 1),
                                              DarkoMenuBarItem(index: 2, flags: .disabled, title: "Italic")])!),
        .menuBarTree(DarkoMenuBarTree(token: 5, version: 3, appPID: 0, status: .notTrusted,
                                      note: "Accessibility")!),
        .menuBarInvoke(DarkoMenuBarInvoke(token: 6, version: 2, appPID: 99, path: [2, 0], title: "Bold")!),
        .menuBarInvoke(DarkoMenuBarInvoke(token: 8, version: 3, appPID: 99, path: [2, 1, 4], title: "Heading 1",
                                          leaseGeneration: 3, leaseToken: 0x0102_0304)!),
        .menuBarResult(DarkoMenuBarResult(token: 6, version: 2, outcome: .pressed)),
        .menuBarResult(DarkoMenuBarResult(token: 7, version: 2, outcome: .changed, note: "Undo Paste")),
        .curtainSet(DarkoCurtainSet(seq: 1, enabled: true, hideLocalCursor: false)),
        .curtainState(DarkoCurtainState(seq: 1, active: true, status: .active, flags: .cursorHidden, epoch: 1,
                                        screens: 2)),
    ]

    /// Every sample round-trips; 20,000 mutations of them (a byte changed, cut short, or lengthened) never trap,
    /// and whatever decodes re-encodes to a body that decodes the same.
    @Test func fuzzMutationsNeverTrapAndRoundTrip() {
        for m in Self.samples {
            #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
            #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        }
        var rng = SplitMix64(seed: 0xDA_2026_0003)
        var decoded: [UInt8: Int] = [:]
        for _ in 0 ..< 20_000 {
            var body = Self.samples[Int(rng.next() % UInt64(Self.samples.count))].encodeBody()
            for _ in 0 ... rng.next() % 3 {
                switch rng.next() % 4 {
                case 0, 1:
                    let i = 1 + Int(rng.next() % UInt64(max(1, body.count - 1)))
                    if i < body.count { body[i] = UInt8(truncatingIfNeeded: rng.next()) }
                case 2:
                    body = Array(body.prefix(1 + Int(rng.next() % UInt64(body.count))))
                default:
                    body += (0 ..< rng.next() % 8).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                }
            }
            guard let m = DarkoExtMessage.decode(body: body) else { continue }
            decoded[m.sub, default: 0] += 1
            #expect(m.sub == body[0])
            #expect(DarkoExtMessage.decode(body: m.encodeBody()) == m)
            if case let .menuBarTree(t) = m {
                #expect(DarkoMenuBarTree.decode(body: Data(t.encodePayload())) == t)
                #expect(t.encodedLength == t.encodePayload().count)
            }
        }
        for sub: UInt8 in [0x60, 0x61, 0x62, 0x63, 0x70, 0x71] {
            #expect(decoded[sub, default: 0] > 100, "sub \(sub) decoded \(decoded[sub, default: 0])")
        }
    }
}
