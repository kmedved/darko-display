import DarkoCore
import Foundation
import Testing

@Suite("Darko stream: deframer, OVERVIEW_THUMB, MENU_TREE, assembler")
struct DarkoStreamTests {
    /// A made-up JPEG-sized blob (not an image; the assembler never decodes).
    static func image(_ n: Int, seed: UInt64 = 1) -> Data {
        var rng = SplitMix64(seed: seed)
        return Data((0 ..< n).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
    }

    static func chunks(_ image: Data, seq: UInt16 = 1, display: UInt32 = 2, at: UInt64 = 1_000)
        -> [OverviewThumbChunk] {
        OverviewThumbChunk.chunks(of: image, seq: seq, displayID: display, width: 480, height: 300, format: .jpeg,
                                  capturedAtUS: at) ?? []
    }

    static func audioTLV(_ type: DarkoStreamType, _ n: Int) -> Data {
        DarkoStream.encodeTLV(type: type.rawValue, body: Data(repeating: UInt8(n & 0xFF), count: n))!
    }

    // MARK: Chunk layout

    @Test func chunkHeaderBytes() throws {
        let c = try #require(OverviewThumbChunk(seq: 0x0102, displayID: 0x0304_0506, chunkIndex: 1, chunkCount: 3,
                                                totalBytes: 20_000, width: 480, height: 300, format: .heic,
                                                capturedAtUS: 0x0102_0304_0506_0708, data: Data([0xAA, 0xBB])))
        let body = [UInt8](c.encodeBody())
        #expect(body == [0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x01, 0x00, 0x03, 0x00, 0x20, 0x4E, 0x00, 0x00,
                         0xE0, 0x01, 0x2C, 0x01, 0x02, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01, 0xAA, 0xBB])
        #expect(body.count == OverviewThumbChunk.headerLength + 2)
        #expect(OverviewThumbChunk.decode(body: c.encodeBody()) == c)
        let tlv = [UInt8](c.encodeTLV())
        #expect(Array(tlv.prefix(2)) == [0x10, 29] && tlv.count == 31)
        #expect(DarkoStreamType.overviewThumb.rawValue == 0x10 && DarkoStreamType.audioFormat.rawValue == 0x01
                && DarkoStreamType.audioPackets.rawValue == 0x02 && DarkoStreamType.menuTree.rawValue == 0x20)
    }

    @Test func chunkBounds() {
        func make(index: UInt16 = 0, count: UInt16 = 1, total: UInt32 = 100, w: UInt16 = 480, h: UInt16 = 300,
                  data: Int = 100) -> OverviewThumbChunk? {
            OverviewThumbChunk(seq: 1, displayID: 1, chunkIndex: index, chunkCount: count, totalBytes: total,
                               width: w, height: h, format: .jpeg, capturedAtUS: 0, data: Data(count: data))
        }
        #expect(make() != nil)
        #expect(make(count: 64, total: 512 * 1024, data: 8192) != nil)
        #expect(make(count: 64, total: 512 * 1024 + 1, data: 8192) == nil) // totalBytes over 512 KiB
        #expect(make(count: 65, total: 1000) == nil) // chunkCount over 64
        #expect(make(count: 0) == nil)
        #expect(make(index: 1, count: 1) == nil) // index past the count
        #expect(make(count: 2, total: 2 * 8192 + 1, data: 100) == nil) // more bytes than the chunks can hold
        #expect(make(total: 0, data: 0) == nil)
        #expect(make(data: 0) == nil)
        #expect(make(count: 2, total: 9000, data: 8193) == nil) // a chunk over 8 KiB
        #expect(make(total: 50, data: 100) == nil) // a chunk bigger than the whole
        #expect(make(w: 0) == nil && make(h: 0) == nil && make(w: 1025) == nil && make(h: 1025) == nil)
        #expect(make(w: 1024, h: 1) != nil)
        // Decoding: a short header, an unknown format.
        let good = make()!.encodeBody()
        #expect(OverviewThumbChunk.decode(body: good.prefix(27)) == nil) // header only, no data
        #expect(OverviewThumbChunk.decode(body: good.prefix(20)) == nil)
        var badFormat = good
        badFormat[good.startIndex + 18] = 3
        #expect(OverviewThumbChunk.decode(body: badFormat) == nil)
    }

    @Test func cuttingAnImage() {
        let c = Self.chunks(Self.image(20_000))
        #expect(c.map(\.data.count) == [8192, 8192, 3616])
        #expect(c.map(\.chunkIndex) == [0, 1, 2] && c.allSatisfy { $0.chunkCount == 3 && $0.totalBytes == 20_000 })
        #expect(Self.chunks(Self.image(512 * 1024)).count == 64)
        #expect(OverviewThumbChunk.chunks(of: Self.image(512 * 1024 + 1), seq: 1, displayID: 1, width: 1, height: 1,
                                          format: .jpeg, capturedAtUS: 0) == nil)
        #expect(OverviewThumbChunk.chunks(of: Data(), seq: 1, displayID: 1, width: 1, height: 1, format: .jpeg,
                                          capturedAtUS: 0) == nil)
        // Every chunk TLV stays far under the 64 KiB cap.
        #expect(c.allSatisfy { $0.encodeTLV().count <= 3 + 27 + 8192 })
    }

    // MARK: Deframer

    @Test func thumbChunksInterleavedWithAudioSurviveAnySplit() {
        let image = Self.image(30_000)
        let thumb = Self.chunks(image)
        var stream = Data()
        var expected: [(UInt8, Int)] = []
        stream.append(Self.audioTLV(.audioFormat, 12))
        expected.append((0x01, 12))
        for (i, c) in thumb.enumerated() {
            stream.append(c.encodeTLV())
            expected.append((0x10, c.encodeBody().count))
            stream.append(Self.audioTLV(.audioPackets, 300 + i))
            expected.append((0x02, 300 + i))
        }
        stream.append(DarkoStream.encodeTLV(type: 0x7E, body: Data([1, 2, 3]))!) // a future type, still framed
        expected.append((0x7E, 3))

        var rng = SplitMix64(seed: 77)
        for split in [1, 2, 7, 4096, stream.count] {
            var deframer = DarkoStreamDeframer()
            var assembler = OverviewThumbAssembler()
            var frames: [(type: UInt8, body: Data)] = []
            var whole: [OverviewThumbAssembler.Thumbnail] = []
            var i = stream.startIndex
            while i < stream.endIndex {
                let n = split == 7 ? Int(rng.next() % 13) + 1 : split // ragged reads
                let end = min(i + n, stream.endIndex)
                deframer.append(stream[i ..< end])
                i = end
                for f in deframer.drain() {
                    frames.append(f)
                    if f.type == DarkoStreamType.overviewThumb.rawValue, let c = OverviewThumbChunk.decode(body: f.body),
                       let t = assembler.receive(c, now: 0) {
                        whole.append(t)
                    }
                }
            }
            #expect(frames.map(\.type) == expected.map(\.0), "split \(split)")
            #expect(frames.map(\.body.count) == expected.map(\.1), "split \(split)")
            #expect(deframer.pendingByteCount == 0 && !deframer.isMalformed)
            #expect(whole.count == 1)
            #expect(whole.first?.image == image)
            #expect(whole.first?.seq == 1 && whole.first?.displayID == 2)
            #expect(whole.first?.width == 480 && whole.first?.height == 300 && whole.first?.format == .jpeg)
        }
    }

    @Test func deframerLimits() {
        // Exactly 64 KiB is taken; one more byte is malformed.
        var ok = DarkoStreamDeframer()
        ok.append(DarkoStream.encodeTLV(type: 2, body: Data(count: 65_536))!)
        #expect(ok.next()?.body.count == 65_536)
        #expect(DarkoStream.encodeTLV(type: 2, body: Data(count: 65_537)) == nil)
        var tooLong = DarkoStreamDeframer()
        tooLong.append([0x02, 0x81, 0x80, 0x04]) // 65,537
        #expect(tooLong.next() == nil && tooLong.isMalformed)
        tooLong.append([0x01, 0x00]) // ignored once malformed
        #expect(tooLong.next() == nil && tooLong.pendingByteCount == 0)
        tooLong.reset() // a new stream
        tooLong.append([0x01, 0x01, 0x09])
        #expect(tooLong.next().map { [$0.type] + [UInt8]($0.body) } == [0x01, 0x09])
        // A fifth length byte is malformed; a non-minimal four-byte length is fine.
        var five = DarkoStreamDeframer()
        five.append([0x01, 0x80, 0x80, 0x80, 0x80, 0x00])
        #expect(five.next() == nil && five.isMalformed)
        var padded = DarkoStreamDeframer()
        padded.append([0x01, 0x82, 0x80, 0x80, 0x00, 0xAA, 0xBB])
        #expect(padded.next().map { [UInt8]($0.body) } == [0xAA, 0xBB])
        // Waiting for more: nothing yet, nothing lost.
        var partial = DarkoStreamDeframer()
        partial.append([0x10, 0x05, 1, 2])
        #expect(partial.next() == nil && !partial.isMalformed && partial.pendingByteCount == 4)
        partial.append([3, 4, 5])
        #expect(partial.next().map { [UInt8]($0.body) } == [1, 2, 3, 4, 5])
        // An empty body is a frame.
        var empty = DarkoStreamDeframer()
        empty.append([0x01, 0x00])
        #expect(empty.next()?.body.isEmpty == true)
    }

    // MARK: 0x20 MENU_TREE

    /// A Mac menu too large to go inline rides the bulk stream as TLV 0x20, between thumbnail chunks, through any
    /// read split; 60 KiB passes, a body over 64 KiB is malformed.
    @Test func menuTreeThroughTheDeframer() throws {
        let items = (0 ..< 500).map { i in
            DarkoMenuBarItem(index: UInt16(i), title: String(repeating: "f", count: 255),
                             key: String(repeating: "k", count: 32))
        }
        let big = try #require(DarkoMenuBarTree.fitting(token: 7, version: 3, appPID: 501, path: [5, 9],
                                                        app: "Pages", bundleID: "com.apple.iWork.Pages",
                                                        items: items))
        #expect(big.flags.contains(.truncatedByBytes))
        let tlv = try #require(big.encodeTLV())
        #expect(tlv.first == 0x20 && tlv.count > 60_000)
        let thumb = Self.chunks(Self.image(9_000))
        var stream = Data()
        stream.append(thumb[0].encodeTLV())
        stream.append(tlv)
        stream.append(thumb[1].encodeTLV())
        for split in [1, 997, 8192, stream.count] {
            var deframer = DarkoStreamDeframer()
            var trees: [DarkoMenuBarTree] = []
            var types: [UInt8] = []
            var i = stream.startIndex
            while i < stream.endIndex {
                let end = min(i + split, stream.endIndex)
                deframer.append(stream[i ..< end])
                i = end
                for f in deframer.drain() {
                    types.append(f.type)
                    if f.type == DarkoStreamType.menuTree.rawValue, let t = DarkoMenuBarTree.decode(body: f.body) {
                        trees.append(t)
                    }
                }
            }
            #expect(types == [0x10, 0x20, 0x10], "split \(split)")
            #expect(trees == [big], "split \(split)")
            #expect(!deframer.isMalformed && deframer.pendingByteCount == 0)
        }

        // Exactly 60 KiB of payload goes whole.
        let sixty = try #require(DarkoStream.encodeTLV(type: DarkoStreamType.menuTree.rawValue,
                                                       body: Data(count: DarkoMenuWire.maxTreePayloadBytes)))
        var exact = DarkoStreamDeframer()
        exact.append(sixty)
        #expect(exact.next()?.body.count == 61_440)
        // 64 KiB + 1 can't be made and, announced, is malformed.
        #expect(DarkoStream.encodeTLV(type: DarkoStreamType.menuTree.rawValue, body: Data(count: 65_537)) == nil)
        var over = DarkoStreamDeframer()
        over.append([0x20, 0x81, 0x80, 0x04]) // 65,537
        #expect(over.next() == nil && over.isMalformed)
        // A malformed tree body is skipped by its reader, not the stream.
        var junk = DarkoStreamDeframer()
        junk.append(DarkoStream.encodeTLV(type: 0x20, body: Data([1, 2, 3]))!)
        let next = junk.next()
        let frame = try #require(next)
        #expect(frame.type == 0x20 && DarkoMenuBarTree.decode(body: frame.body) == nil && !junk.isMalformed)
    }

    // MARK: Assembler

    @Test func resetMidThumbnailDiscardsIt() {
        var a = OverviewThumbAssembler()
        let c = Self.chunks(Self.image(20_000))
        #expect(a.receive(c[0], now: 0) == nil)
        #expect(a.receive(c[1], now: 0.1) == nil)
        a.reset()
        #expect(a.pendingKeys.isEmpty && a.currentSeq == nil)
        #expect(a.drops.last?.reason == .reset)
        #expect(a.receive(c[2], now: 0.2) == nil) // its start is gone
        // The whole thumbnail sent again after the reset arrives.
        var last: OverviewThumbAssembler.Thumbnail?
        for chunk in c { last = a.receive(chunk, now: 1) }
        #expect(last?.image.count == 20_000)
    }

    @Test func newerSeqSupersedesAndOlderIsIgnored() {
        var a = OverviewThumbAssembler()
        let old = Self.chunks(Self.image(20_000, seed: 1), seq: 7)
        let new = Self.chunks(Self.image(9_000, seed: 2), seq: 8)
        _ = a.receive(old[0], now: 0)
        _ = a.receive(new[0], now: 0.1)
        #expect(a.drops.map(\.reason) == [.superseded])
        #expect(a.pendingKeys == [OverviewThumbAssembler.Key(seq: 8, displayID: 2)])
        #expect(a.receive(old[1], now: 0.2) == nil) // stale: ignored, doesn't disturb the new one
        #expect(a.receive(new[1], now: 0.3)?.image == Self.image(9_000, seed: 2))
        // Serial order wraps: 0 is newer than 0xFFFF.
        #expect(OverviewThumbAssembler.isNewer(0, than: 0xFFFF))
        #expect(!OverviewThumbAssembler.isNewer(0xFFFF, than: 0))
        #expect(!OverviewThumbAssembler.isNewer(5, than: 5))
        var w = OverviewThumbAssembler()
        let before = Self.chunks(Self.image(9_000), seq: 0xFFFF)
        let after = Self.chunks(Self.image(100), seq: 0)
        _ = w.receive(before[0], now: 0)
        #expect(w.receive(after[0], now: 0)?.image.count == 100)
        #expect(w.drops.map(\.reason) == [.superseded])
    }

    @Test func idleForFiveSecondsTimesOut() {
        var a = OverviewThumbAssembler()
        let c = Self.chunks(Self.image(20_000))
        _ = a.receive(c[0], now: 10)
        _ = a.receive(c[1], now: 14.5) // 4.5 s idle: still fine
        #expect(a.expire(now: 19.25).isEmpty)
        #expect(a.expire(now: 19.5) == [OverviewThumbAssembler.Key(seq: 1, displayID: 2)]) // 5 s since the last chunk
        #expect(a.drops.last?.reason == .timedOut)
        #expect(a.receive(c[2], now: 20) == nil)
        // A late chunk itself triggers the expiry.
        var b = OverviewThumbAssembler()
        _ = b.receive(c[0], now: 0)
        _ = b.receive(c[1], now: 0.25)
        #expect(b.receive(c[2], now: 5.25) == nil)
        #expect(b.drops.map(\.reason) == [.timedOut])
        #expect(OverviewThumbAssembler.timeout == 5)
    }

    @Test func outOfOrderOrMismatchedChunksDropTheThumbnail() throws {
        let c = Self.chunks(Self.image(20_000))
        var skip = OverviewThumbAssembler()
        _ = skip.receive(c[0], now: 0)
        #expect(skip.receive(c[2], now: 0) == nil)
        #expect(skip.drops.map(\.reason) == [.outOfOrder] && skip.pendingKeys.isEmpty)

        var mismatch = OverviewThumbAssembler()
        _ = mismatch.receive(c[0], now: 0)
        var other = c[1]
        other.capturedAtUS += 1 // a different capture
        #expect(mismatch.receive(other, now: 0) == nil)
        #expect(mismatch.drops.map(\.reason) == [.mismatched])

        // A restart at index 0 replaces the partial.
        var restart = OverviewThumbAssembler()
        _ = restart.receive(c[0], now: 0)
        _ = restart.receive(c[0], now: 0)
        _ = restart.receive(c[1], now: 0)
        #expect(restart.receive(c[2], now: 0)?.image.count == 20_000)
        #expect(restart.drops.map(\.reason) == [.outOfOrder])

        // Chunks whose sizes don't add up to totalBytes never complete.
        let short = try #require(OverviewThumbChunk(seq: 1, displayID: 9, chunkIndex: 0, chunkCount: 2,
                                                    totalBytes: 10_000, width: 1, height: 1, format: .jpeg,
                                                    capturedAtUS: 0, data: Data(count: 100)))
        let tail = try #require(OverviewThumbChunk(seq: 1, displayID: 9, chunkIndex: 1, chunkCount: 2,
                                                   totalBytes: 10_000, width: 1, height: 1, format: .jpeg,
                                                   capturedAtUS: 0, data: Data(count: 100)))
        var sum = OverviewThumbAssembler()
        _ = sum.receive(short, now: 0)
        #expect(sum.receive(tail, now: 0) == nil)
        #expect(sum.drops.map(\.reason) == [.mismatched] && sum.pendingKeys.isEmpty)
    }

    @Test func severalDisplaysOfOneSeq() {
        var a = OverviewThumbAssembler()
        let one = Self.chunks(Self.image(9_000, seed: 1), display: 1)
        let two = Self.chunks(Self.image(9_000, seed: 2), display: 2)
        _ = a.receive(one[0], now: 0)
        _ = a.receive(two[0], now: 0)
        #expect(a.pendingKeys.count == 2)
        #expect(a.receive(two[1], now: 0)?.displayID == 2)
        #expect(a.receive(one[1], now: 0)?.displayID == 1)
        #expect(a.drops.isEmpty)
        // No more than `maxPartials` at once: the stalest goes.
        var many = OverviewThumbAssembler()
        for d in 0 ... UInt32(OverviewThumbAssembler.maxPartials) {
            _ = many.receive(Self.chunks(Self.image(9_000), display: d)[0], now: Double(d) / 8)
        }
        #expect(many.pendingKeys.count == OverviewThumbAssembler.maxPartials)
        #expect(!many.pendingKeys.contains(OverviewThumbAssembler.Key(seq: 1, displayID: 0)))
        #expect(many.drops.map(\.reason) == [.tooManyPartials])
    }
}
