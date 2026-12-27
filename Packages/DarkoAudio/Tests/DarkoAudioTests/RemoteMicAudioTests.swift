// DarkoAudio tests — the iPhone as the Mac's microphone: the mono codec, the driver's ring (the driver's own C, through
// DarkoMicRingBuffer), its feed, and the default input lent and given back.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import DarkoAudioCodec
import DarkoAudioHost
import DarkoMicRingBuffer
import Foundation
import Testing

@Suite("Remote mic: the codec")
struct MonoAudioCodecTests {
    /// A second of a voice-like tone, a packet per 10 ms.
    private static func tone(frames: Int) -> [Float] {
        (0..<frames).map { Float(0.2 * sin(2 * .pi * 220 * Double($0) / 48_000) + 0.05 * sin(2 * .pi * 1_375 * Double($0) / 48_000)) }
    }

    @Test("48 kHz mono at 32 kbps, 10 ms a packet, decodes to what went in")
    func roundTrip() throws {
        let encoder = try MonoAudioEncoder()
        let decoder = try MonoAudioDecoder(cookie: encoder.cookie)
        #expect(!encoder.cookie.isEmpty && encoder.cookie.count <= 128 && encoder.priming > 0)
        let F = MonoAudioEncoder.framesPerPacket
        #expect(F == 480 && MonoAudioEncoder.bitrate == 32_000)
        let sound = Self.tone(frames: 100 * F)
        var bytes = 0
        var decoded: [Float] = []
        for k in 0..<100 {
            let packet = try #require(encoder.encode(Array(sound[k * F..<(k + 1) * F])))
            bytes += packet.count
            let frames = try #require(decoder.decode(packet))
            #expect(frames.count == F)
            decoded += frames
        }
        let kbps = Double(bytes * 8) / 1000
        #expect((24...40).contains(kbps), "\(kbps) kbps")
        // Frame n of the input comes out at n + priming; the codec's own error is far below −20 dB.
        let range = 10 * F..<90 * F
        let error = range.reduce(0.0) { $0 + pow(Double(decoded[$1 + encoder.priming] - sound[$1]), 2) }
        let signal = range.reduce(0.0) { $0 + pow(Double(sound[$1]), 2) }
        #expect(10 * log10(error / signal) < -20, "\(10 * log10(error / signal)) dB")

        #expect(encoder.encode([Float](repeating: 0, count: F - 1)) == nil && decoder.decode(Data()) == nil)
        encoder.reset()
        decoder.reset()
        #expect(encoder.encode(Array(sound[0..<F])) != nil)
    }
}

/// The driver's ring, with a clock of its own (host ticks: here a tick is a microsecond).
private final class Ring {
    let ring = darko_mic_ring_create()
    var now: UInt64 = 1_000
    var leaseUS: UInt64 = 1_000_000
    /// The device's timeline: the sample the next read starts at.
    var sampleTime: Int64 = 0

    deinit { darko_mic_ring_destroy(ring) }

    static let frames = Int(DARKO_MIC_RING_FRAMES), cushion = Int(DARKO_MIC_RING_CUSHION)

    func write(_ frames: [Float], session: UInt32 = 1) {
        darko_mic_ring_write(ring, session, frames, UInt32(frames.count), now, now + leaseUS)
    }

    /// The frames, and how many of them were the iPhone's.
    func read(_ count: Int, at time: Int64? = nil) -> (frames: [Float], live: Int) {
        var out = [Float](repeating: -1, count: count)
        let live = darko_mic_ring_read(ring, time ?? sampleTime, &out, UInt32(count), now)
        if time == nil { sampleTime += Int64(count) }
        return (out, Int(live))
    }

    var buffered: Int { Int(darko_mic_ring_buffered(ring)) }
}

/// `from`, `from + 1`, … as samples: every frame says which one it is (exact in a Float up to 2²⁴).
private func ramp(_ from: Int, _ count: Int) -> [Float] { (from..<from + count).map(Float.init) }
private func silence(_ count: Int) -> [Float] { [Float](repeating: 0, count: count) }

@Suite("Remote mic: the driver's ring")
struct DarkoMicRingTests {
    @Test("Waits for its cushion, then plays every frame once, in order, many times round the ring")
    func wraparound() {
        let r = Ring()
        r.write(ramp(1, 960))
        #expect(r.read(512) == (silence(512), 0), "20 ms isn't enough to start on")
        var written = 960, heard = 0
        // Five times round, in the iPhone's 20 ms and Core Audio's 512.
        while heard < 5 * Ring.frames {
            while written - heard < Ring.cushion + 512 {
                r.write(ramp(written + 1, 960))
                written += 960
            }
            let (frames, live) = r.read(512)
            #expect(live == 512 && frames == ramp(heard + 1, 512))
            heard += 512
            #expect(r.buffered == written - heard)
        }
        #expect(darko_mic_ring_overruns(r.ring) == 0 && darko_mic_ring_underruns(r.ring) == 0)
    }

    @Test("Full, it drops the oldest frames")
    func overrun() {
        let r = Ring()
        for k in 0..<5 { r.write(ramp(1 + k * 4096, 4096)) }
        #expect(darko_mic_ring_overruns(r.ring) == 1 && r.buffered == Ring.frames)
        #expect(r.read(512).frames == ramp(4097, 512), "the newest 341 ms, from their start")
        // A reader left behind by a whole ring goes on from the oldest frame still there.
        for k in 5..<10 { r.write(ramp(1 + k * 4096, 4096)) }
        let (frames, live) = r.read(512)
        #expect(live == 512 && frames == ramp(10 * 4096 - Ring.frames + 1, 512))
    }

    @Test("Out of sound: zeros, and the cushion again before more")
    func underrun() {
        let r = Ring()
        r.write(ramp(1, 3000))
        #expect(r.read(1000).live == 1000)
        #expect(r.read(1000).live == 1000)
        let (frames, live) = r.read(1500)
        #expect(live == 1000 && frames == ramp(2001, 1000) + silence(500), "what there is, then silence")
        #expect(darko_mic_ring_underruns(r.ring) == 1)
        r.write(ramp(3001, 960))
        #expect(r.read(512) == (silence(512), 0))
        r.write(ramp(3961, 1920))
        #expect(r.read(512) == (ramp(3001, 512), 512), "nothing of it lost")
        #expect(darko_mic_ring_underruns(r.ring) == 1)
    }

    @Test("Past its lease: pure silence, and what waited is never heard")
    func leaseExpiry() {
        let r = Ring()
        r.write(ramp(1, 4096))
        #expect(r.read(512).live == 512)
        r.now += r.leaseUS - 1
        #expect(r.read(512).live == 512)
        r.now += 1
        #expect(r.read(512) == (silence(512), 0) && r.buffered == 0)
        // Speaking again: only the new frames, with or without a read in between.
        r.write(ramp(10_001, 4096))
        #expect(r.read(512).frames == ramp(10_001, 512))
        r.now += r.leaseUS
        r.write(ramp(20_001, 4096))
        #expect(r.read(512).frames == ramp(20_001, 512))
    }

    @Test("A stop is silence at the next read; another session never hears the last one")
    func stop() {
        let r = Ring()
        r.write(ramp(1, 4096))
        #expect(r.read(512).live == 512)
        darko_mic_ring_stop(r.ring)
        #expect(r.read(512) == (silence(512), 0) && r.buffered == 0)
        #expect(!darko_mic_ring_lease_active(r.ring, r.now))
        r.write(ramp(1, 4096), session: 2)
        r.write(ramp(30_001, 4096), session: 3)
        #expect(r.read(512).frames == ramp(30_001, 512))
    }

    @Test("Two apps recording at once hear the same thing, whatever their buffers")
    func twoReaders() {
        let r = Ring()
        r.write(ramp(1, 8192))
        var a: [Float] = [], b: [Float] = []
        for k in 0..<8 {
            a += r.read(512, at: Int64(k * 512)).frames
            if k % 4 == 3 { b += r.read(2048, at: Int64((k - 3) * 512)).frames }
        }
        #expect(a == ramp(1, 4096) && b == a)
        #expect(r.buffered == 4096, "counted once")
    }

    @Test("Written and read on two threads, every frame heard is the one due")
    func concurrent() async {
        let r = UncheckedSendableBox(Ring())
        let total = 400 * 480
        let writer = Task.detached {
            for k in 0..<400 {
                while r.value.buffered > Ring.frames / 2 { await Task.yield() }
                darko_mic_ring_write(r.value.ring, 1, ramp(1 + k * 480, 480), 480, 1, .max)
            }
        }
        var last: Float = 0, heard = 0, wrong = 0, sampleTime: Int64 = 0
        var out = [Float](repeating: 0, count: 256)
        let deadline = Date().addingTimeInterval(20)
        while last < Float(total - Ring.cushion - 512), Date() < deadline {
            let live = darko_mic_ring_read(r.value.ring, sampleTime, &out, 256, 1)
            sampleTime += 256
            for sample in out where sample != 0 {
                if sample != last + 1 { wrong += 1 }
                last = sample
                heard += 1
            }
            if live == 0 { await Task.yield() }
        }
        await writer.value
        #expect(wrong == 0 && heard > total / 2, "\(wrong) out of place of \(heard)")
    }

    private struct UncheckedSendableBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }
}

@Suite("Remote mic: the driver's feed")
struct DarkoMicFeedTests {
    private static func parse(_ data: Data) -> (header: DarkoMicFeedHeader, frames: UInt32)? {
        var header = DarkoMicFeedHeader(), frames: UInt32 = 0
        let ok = data.withUnsafeBytes {
            darko_mic_feed_parse($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &header, &frames)
        }
        return ok ? (header, frames) : nil
    }

    @Test("The driver reads what the Host writes, and refuses anything else")
    func parsing() throws {
        let feed = DarkoMicFeed.data(sessionID: 7, leaseMS: 1000, frames: ramp(1, 960))
        #expect(feed.count == 16 + 960 * 4)
        let read = try #require(Self.parse(feed))
        #expect(read.header.sessionID == 7 && read.header.leaseMS == 1000 && read.frames == 960)
        #expect(Self.parse(DarkoMicFeed.data(sessionID: 7, leaseMS: 60_000, frames: [1]))?.header.leaseMS == 2000)
        #expect(Self.parse(DarkoMicFeed.data(sessionID: 7, leaseMS: 1, frames: ramp(0, DarkoMicFeed.maxFrames))) != nil)

        var otherMagic = feed, otherVersion = feed
        otherMagic[0] ^= 1
        otherVersion[4] = 2
        for bad in [Data(), feed.prefix(15), feed.prefix(16), feed.prefix(18), otherMagic, otherVersion,
                    DarkoMicFeed.data(sessionID: 0, leaseMS: 1000, frames: [1]),
                    DarkoMicFeed.data(sessionID: 7, leaseMS: 0, frames: [1]),
                    DarkoMicFeed.data(sessionID: 7, leaseMS: 1000, frames: ramp(0, DarkoMicFeed.maxFrames + 1))] {
            #expect(Self.parse(Data(bad)) == nil, "\(bad.count) bytes")
        }
    }

    /// What the driver was given.
    private final class Sink: DarkoMicSink, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [Data?] = []
        private var refusal: OSStatus = noErr

        /// Each feed's bytes; nil: a stop.
        var calls: [Data?] { lock.withLock { log } }
        func refuse(_ status: OSStatus) { lock.withLock { refusal = status } }
        func feed(_ data: Data) -> OSStatus { lock.withLock { log.append(data); return refusal } }
        func stop() -> OSStatus { lock.withLock { log.append(nil); return refusal } }
    }

    private static func frames(_ data: Data?) -> [Float] {
        guard let data else { return [] }
        return data.dropFirst(16).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    @Test("Packets reach the driver decoded; the first after a gap is silence; the end is a stop, and nothing after it")
    func feeder() throws {
        let encoder = try MonoAudioEncoder()
        let packets = (0..<8).map { k in
            encoder.encode((0..<480).map { Float(0.3 * sin(2 * .pi * 300 * Double(k * 480 + $0) / 48_000)) })!
        }
        let sink = Sink(), feeder = RemoteMicFeeder()
        try feeder.begin(sessionID: 5, framesPerPacket: 480, cookie: encoder.cookie, sink: sink) { _ in }
        #expect(sink.calls == [nil], "whatever was playing goes first")
        feeder.push(sessionID: 5, seq: 0, packets: Array(packets[0..<2]))
        feeder.push(sessionID: 4, seq: 2, packets: Array(packets[2..<4])) // another session's
        feeder.push(sessionID: 5, seq: 2, packets: Array(packets[2..<4]))
        feeder.push(sessionID: 5, seq: 6, packets: Array(packets[6..<8])) // two are missing
        feeder.end()
        feeder.push(sessionID: 5, seq: 8, packets: Array(packets[0..<2]))
        feeder.end()
        let calls = sink.calls
        #expect(calls.count == 5 && calls.last == .some(nil))
        #expect(calls[1...3].allSatisfy { Self.frames($0).count == 960 })
        func loud(_ call: Int, _ packet: Int) -> Bool {
            Self.frames(calls[call])[packet * 480..<(packet + 1) * 480].contains { abs($0) > 0.1 }
        }
        #expect(!loud(1, 0) && loud(1, 1) && loud(2, 0) && loud(2, 1) && !loud(3, 0) && loud(3, 1))
    }

    @Test("A driver that refuses this Host says so: at the start, and once later on")
    func refusals() async throws {
        let encoder = try MonoAudioEncoder()
        let sink = Sink(), feeder = RemoteMicFeeder()
        sink.refuse(-1)
        #expect(throws: (any Error).self) {
            try feeder.begin(sessionID: 1, framesPerPacket: 480, cookie: encoder.cookie, sink: sink) { _ in }
        }
        sink.refuse(noErr)
        let refused = AsyncStream.makeStream(of: OSStatus.self)
        try feeder.begin(sessionID: 1, framesPerPacket: 480, cookie: encoder.cookie, sink: sink) {
            refused.continuation.yield($0)
        }
        sink.refuse(-2)
        let packet = try #require(encoder.encode(silence(480)))
        feeder.push(sessionID: 1, seq: 0, packets: [packet])
        feeder.push(sessionID: 1, seq: 1, packets: [packet])
        feeder.end()
        refused.continuation.finish()
        var statuses: [OSStatus] = []
        for await status in refused.stream { statuses.append(status) }
        #expect(statuses == [-2])
    }
}

/// A Mac's inputs, made up.
@MainActor
private final class FakeInputs: DefaultInputSystem {
    var inputDevices: [AudioInputDevice]
    var defaultInputUID: String?
    var refuses = false
    /// Seen as the default changes: whether the ledger was there by then.
    var onSet: () -> Void = {}

    init(_ uids: [String], default current: String?) {
        inputDevices = uids.map { AudioInputDevice(uid: $0, name: $0.capitalized) }
        defaultInputUID = current
    }

    func setDefaultInput(uid: String) -> Bool {
        onSet()
        guard !refuses, inputDevices.contains(where: { $0.uid == uid }) else { return false }
        defaultInputUID = uid
        return true
    }
}

@MainActor
@Suite("Remote mic: the Mac's default input, lent and given back")
struct DefaultInputSwitchLedgerTests {
    private static let darko = "darko"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("darko-mic-\(UUID())")
    private var file: URL { directory.appendingPathComponent(DefaultInputSwitchLedger.fileName) }
    private var written: Bool { FileManager.default.fileExists(atPath: file.path) }

    private func ledger(_ inputs: FakeInputs) -> DefaultInputSwitchLedger {
        DefaultInputSwitchLedger(system: inputs, virtualMicUID: Self.darko, directory: directory)
    }

    @Test("Written down before the switch (0600), given back, and forgotten")
    func lentAndGivenBack() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = FakeInputs(["built-in", "usb", Self.darko], default: "usb")
        var sawEntry = false
        inputs.onSet = { sawEntry = sawEntry || written }
        let ledger = ledger(inputs)
        #expect(ledger.switchToVirtualMic() == .switched && inputs.defaultInputUID == Self.darko && sawEntry)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1, "nothing half-written")
        #expect(ledger.switchToVirtualMic() == .switched && written, "again changes nothing")
        ledger.restore()
        #expect(inputs.defaultInputUID == "usb" && !written)
        ledger.restore()
        #expect(inputs.defaultInputUID == "usb")
    }

    @Test("Never while another microphone is in use; Darko Microphone in use is what it is for")
    func busyElsewhere() {
        let inputs = FakeInputs(["built-in", "usb", Self.darko], default: "built-in")
        inputs.inputDevices[1].isRecording = true
        #expect(ledger(inputs).switchToVirtualMic() == .busyOtherMic(name: "Usb"))
        #expect(inputs.defaultInputUID == "built-in" && !written)
        inputs.inputDevices[1].isRecording = false
        inputs.inputDevices[2].isRecording = true
        #expect(ledger(inputs).switchToVirtualMic() == .switched)
        ledger(inputs).restore()
        #expect(inputs.defaultInputUID == "built-in")
        #expect(ledger(FakeInputs(["built-in"], default: "built-in")).switchToVirtualMic() == .driverMissing)
    }

    @Test("A choice made in System Settings meanwhile stands")
    func respectsTheUser() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = FakeInputs(["built-in", "usb", Self.darko], default: "usb")
        let ledger = ledger(inputs)
        #expect(ledger.switchToVirtualMic() == .switched)
        inputs.defaultInputUID = "built-in"
        ledger.restore()
        #expect(inputs.defaultInputUID == "built-in" && !written)
    }

    @Test("A crash's switch is undone at the next launch, and nothing else is touched")
    func launchRecovery() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = FakeInputs(["built-in", Self.darko], default: "built-in")
        ledger(inputs).recoverAtLaunch()
        #expect(inputs.defaultInputUID == "built-in")
        #expect(ledger(inputs).switchToVirtualMic() == .switched)
        // (the process dies here)
        ledger(inputs).recoverAtLaunch()
        #expect(inputs.defaultInputUID == "built-in" && !written)
        #expect(ledger(inputs).switchToVirtualMic() == .switched)
        inputs.refuses = true
        ledger(inputs).recoverAtLaunch()
        #expect(written, "kept for the next try")
        inputs.refuses = false
        try? Data("junk".utf8).write(to: file)
        ledger(inputs).recoverAtLaunch()
        #expect(!written)
    }

    @Test("The one before unplugged: another real one; none before: nothing to give back; a refusal leaves no entry")
    func edges() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = FakeInputs(["usb", Self.darko, "built-in"], default: "usb")
        #expect(ledger(inputs).switchToVirtualMic() == .switched)
        inputs.inputDevices.removeFirst()
        ledger(inputs).restore()
        #expect(inputs.defaultInputUID == "built-in" && !written)

        let mini = FakeInputs([Self.darko], default: nil)
        #expect(ledger(mini).switchToVirtualMic() == .switched && !written)
        ledger(mini).restore()
        #expect(mini.defaultInputUID == Self.darko)

        inputs.refuses = true
        #expect(ledger(inputs).switchToVirtualMic() == .failed)
        #expect(inputs.defaultInputUID == "built-in" && !written)
    }

    @Test("Restore keeps its record when Core Audio has no default yet or no real microphone is attached")
    func preservesLedgerUntilRestored() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let studio = FakeInputs(["usb", Self.darko], default: "usb")
        #expect(ledger(studio).switchToVirtualMic() == .switched && written)
        // Core Audio hasn't reported a default input yet at early launch: keep the record.
        studio.defaultInputUID = nil
        ledger(studio).recoverAtLaunch()
        #expect(written && studio.defaultInputUID == nil)
        // Darko is still default, and the USB mic is unplugged with no other real mic attached: keep the record.
        studio.defaultInputUID = Self.darko
        studio.inputDevices = [AudioInputDevice(uid: Self.darko, name: "Darko")]
        ledger(studio).recoverAtLaunch()
        #expect(written && studio.defaultInputUID == Self.darko)
        // Once the USB mic returns, recovery restores it and deletes the record.
        studio.inputDevices.insert(AudioInputDevice(uid: "usb", name: "USB"), at: 0)
        ledger(studio).recoverAtLaunch()
        #expect(!written && studio.defaultInputUID == "usb")
    }

    #if os(macOS)
    @Test("This Mac's own inputs can be read")
    func liveInputs() {
        let system = CoreAudioDefaultInputSystem()
        if let current = system.defaultInputUID { #expect(system.inputDevices.contains { $0.uid == current }) }
    }
    #endif
}

@MainActor
private final class LedgerOutputs: OutputMuteSystem {
    var defaultOutput: AudioOutputRoute?
    var mutes: [String: UInt32] = [:]
    var onSet: (String, Bool) -> Void = { _, _ in }
    var delaysMute = false

    func mute(uid: String) -> UInt32? { mutes[uid] }
    func setMute(uid: String, muted: Bool) -> Bool {
        onSet(uid, muted)
        if !delaysMute { mutes[uid] = muted ? 1 : 0 }
        return true
    }
}

@MainActor
@Suite("Keep This Mac Quiet: outputs and recovery")
struct OutputMuteLedgerTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("darko-quiet-\(UUID())")
    private var file: URL { directory.appendingPathComponent(OutputMuteLedger.fileName) }
    private var written: Bool { FileManager.default.fileExists(atPath: file.path) }
    private let speakers = AudioOutputDevice(uid: "built-in", name: "Speakers", kind: .speaker)
    private let display = AudioOutputDevice(uid: "display", name: "Display", kind: .speaker)
    private let headphones = AudioOutputDevice(uid: "headphones", name: "Headphones", kind: .headphones)

    private func ledger(_ outputs: LedgerOutputs) -> OutputMuteLedger {
        OutputMuteLedger(system: outputs, directory: directory)
    }

    @Test("Only available, unmuted speakers in the aggregate are recorded and muted")
    func aggregate() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputs = LedgerOutputs()
        let virtual = AudioOutputDevice(uid: "virtual", name: "Virtual", kind: .other)
        let fixed = AudioOutputDevice(uid: "fixed", name: "Fixed", kind: .speaker)
        outputs.defaultOutput = AudioOutputRoute(uid: "aggregate", name: "Computer Audio + Speakers",
                                                devices: [virtual, speakers, display, fixed, headphones])
        outputs.mutes = [speakers.uid: 0, display.uid: 1, virtual.uid: 0, headphones.uid: 0]
        var recordedBeforeMute = false
        outputs.onSet = { uid, muted in
            if muted {
                let uids = try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))
                recordedBeforeMute = uids == [uid]
            }
        }
        let ledger = ledger(outputs)
        #expect(ledger.apply() == .muted(speakers.name) && recordedBeforeMute)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(outputs.mutes == [speakers.uid: 1, display.uid: 1, virtual.uid: 0, headphones.uid: 0])
        #expect(ledger.restore() && !written)
        #expect(outputs.mutes == [speakers.uid: 0, display.uid: 1, virtual.uid: 0, headphones.uid: 0])
    }

    @Test("A local unmute wins through route changes and until a new session")
    func localUnmute() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputs = LedgerOutputs()
        let builtIn = AudioOutputRoute(uid: speakers.uid, name: speakers.name, devices: [speakers])
        outputs.defaultOutput = builtIn
        outputs.mutes = [speakers.uid: 0, display.uid: 0, headphones.uid: 0]
        let ledger = ledger(outputs)
        #expect(ledger.apply() == .muted(speakers.name))
        outputs.mutes[speakers.uid] = 0
        #expect(ledger.apply() == .overridden(speakers.name) && !written)
        outputs.defaultOutput = AudioOutputRoute(uid: display.uid, name: display.name, devices: [display])
        #expect(ledger.apply() == .muted(display.name))
        outputs.defaultOutput = AudioOutputRoute(uid: headphones.uid, name: headphones.name, devices: [headphones])
        #expect(ledger.apply() == .headphones(headphones.name))
        #expect(outputs.mutes[display.uid] == 0 && outputs.mutes[headphones.uid] == 0)
        outputs.defaultOutput = builtIn
        #expect(ledger.apply() == .overridden(speakers.name) && outputs.mutes[speakers.uid] == 0)
        ledger.endSession()
        #expect(ledger.apply() == .muted(speakers.name))
        ledger.endSession()
        #expect(outputs.mutes[speakers.uid] == 0 && !written)
    }

    @Test("Speakers already muted at the Mac stay the Mac's own")
    func alreadyMuted() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputs = LedgerOutputs()
        outputs.defaultOutput = AudioOutputRoute(uid: speakers.uid, name: speakers.name, devices: [speakers])
        outputs.mutes[speakers.uid] = 1
        let ledger = ledger(outputs)
        #expect(ledger.apply() == .muted(speakers.name) && !written)
        #expect(ledger.restore() && outputs.mutes[speakers.uid] == 1)
        #expect(ledger.apply() == .muted(speakers.name))
        outputs.mutes[speakers.uid] = 0
        #expect(ledger.apply() == .overridden(speakers.name) && outputs.mutes[speakers.uid] == 0 && !written)
    }

    @Test("Crash recovery retains an unplugged output and restores it when it returns")
    func unpluggedAtLaunch() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputs = LedgerOutputs()
        outputs.defaultOutput = AudioOutputRoute(uid: display.uid, name: display.name, devices: [display])
        outputs.mutes[display.uid] = 0
        #expect(ledger(outputs).apply() == .muted(display.name))
        outputs.mutes.removeValue(forKey: display.uid)
        let reopened = ledger(outputs)
        reopened.recoverAtLaunch()
        #expect(written)
        outputs.mutes[display.uid] = 1
        #expect(reopened.restore() && !written && outputs.mutes[display.uid] == 0)
    }

    @Test("Sound can stop before Core Audio applies the mute")
    func soundStopsDuringMute() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputs = LedgerOutputs()
        outputs.defaultOutput = AudioOutputRoute(uid: speakers.uid, name: speakers.name, devices: [speakers])
        outputs.mutes[speakers.uid] = 0
        outputs.delaysMute = true
        let ledger = ledger(outputs)
        #expect(ledger.apply() == .muted(speakers.name) && written)
        #expect(ledger.restore() && written)
        outputs.mutes[speakers.uid] = 1
        #expect(ledger.restore() && written)
        outputs.mutes[speakers.uid] = 0
        #expect(ledger.restore() && !written)
    }
}
