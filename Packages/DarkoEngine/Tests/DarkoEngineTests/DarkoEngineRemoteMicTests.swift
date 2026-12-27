import Foundation
import Testing
import GlassActCore
import DarkoCore
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

// The Viewer as the Mac's microphone: who may, what is refused or dropped, and everything that ends it. In the same
// serialized suite as the others.
extension DarkoEngineTests {
    /// What reached the Host app's microphone.
    private struct Heard: Equatable, Sendable {
        var sessionID: UInt32
        var seq: UInt32
        var packets: [Data]
    }

    /// A Host app with the driver installed, and what the Viewer was told.
    @MainActor
    private final class Mic {
        let rig: Rig
        let heard = Log<Heard>()
        var starts: [UInt32] = []
        var stops = 0
        var answer: (status: DarkoRemoteMicStatus, note: String) = (.active, "")
        var states: [DarkoRemoteMicState] = []

        init(_ rig: Rig) {
            self.rig = rig
            let heard = heard
            rig.host.onRemoteMicStart = { [unowned self] start in
                starts.append(start.sessionID)
                return answer
            }
            rig.host.onRemoteMicAudio = { heard.append(Heard(sessionID: $0, seq: $1, packets: $2)) }
            rig.host.onRemoteMicStop = { [unowned self] in stops += 1 }
            rig.viewer.onRemoteMicState = { [unowned self] in states.append($0) }
            offer([.driverInstalled])
        }

        func offer(_ flags: DarkoRemoteMicFlags, mode: DarkoRemoteMicMode = .ask) {
            rig.host.sendRemoteMicCaps(DarkoRemoteMicCaps(flags: flags, mode: mode))
        }

        static func start(_ session: UInt32, seq: UInt16 = 1, codec: UInt8 = 1) -> DarkoRemoteMicStart {
            DarkoRemoteMicStart(seq: seq, sessionID: session, codec: codec, leaseTTLMs: 600, cookie: [1, 2, 3])!
        }

        /// Starts `session` and waits for its answer.
        func start(_ session: UInt32) async -> DarkoRemoteMicStatus? {
            let before = states.count
            #expect(rig.viewer.sendRemoteMicStart(Self.start(session)))
            #expect(await rig.until { states.count > before })
            return states.last?.status
        }

        /// One packet, and whether the Viewer sent it.
        @discardableResult
        func say(_ session: UInt32, _ seq: UInt32) -> Bool {
            rig.viewer.sendRemoteMicAudio(DarkoRemoteMicAudio(sessionID: session, seq: seq, packets: [[UInt8(seq), 7]])!)
        }

        func ended(_ status: DarkoRemoteMicStatus) async -> Bool {
            await rig.until { stops == 1 && states.last?.status == status && rig.viewer.remoteMicCaps?.active == false }
        }
    }

    /// A person's session: the sound reaches the Host app in order, from the engine's queue; their stop ends it, and
    /// nothing said after it is heard.
    @Test func dec09_remoteMic_aPersonsSession() async throws {
        let rig = Rig("mic"), mic = Mic(rig)
        try await rig.startAndOpen()
        #expect(await rig.until { rig.viewer.remoteMicCaps != nil }, "after EXT_HELLO")
        #expect(rig.viewer.remoteMicCaps == DarkoRemoteMicCaps(flags: [.driverInstalled, .canUse], mode: .ask))

        #expect(await mic.start(7) == .active)
        #expect(rig.viewer.remoteMicState == DarkoRemoteMicState(seq: 1, sessionID: 7, status: .active, leaseGrantedMs: 600))
        #expect(await rig.until { rig.viewer.remoteMicCaps?.active == true && rig.viewer.remoteMicCaps?.activeSessionID == 7 })
        #expect(mic.say(7, 0) && mic.say(7, 1) && mic.say(6, 2), "another session's number")
        #expect(await rig.until { mic.heard.all.count == 2 })
        await rig.idle(0.1)
        #expect(mic.heard.all == [Heard(sessionID: 7, seq: 0, packets: [Data([0, 7])]),
                                  Heard(sessionID: 7, seq: 1, packets: [Data([1, 7])])])

        #expect(rig.viewer.sendRemoteMicStop(DarkoRemoteMicStop(sessionID: 7, reason: .user)))
        mic.say(7, 2)
        #expect(await mic.ended(.off))
        await rig.idle(0.1)
        #expect(mic.heard.all.count == 2 && mic.starts == [7])

        // A second start takes the first one's place.
        #expect(await mic.start(8) == .active && mic.starts == [7, 8])
        #expect(await mic.start(9) != nil && mic.stops == 2)
        #expect(await rig.until { rig.viewer.remoteMicCaps?.activeSessionID == 9 })
        rig.end()
        #expect(mic.stops == 3 && rig.viewer.remoteMicCaps == nil && rig.viewer.remoteMicState == nil)
    }

    /// Refused before the Host app is asked: a view-only key and an agent (who aren't told who listens either), a locked
    /// Mac, a codec or packet size this build doesn't know, and a Host without the feature. The Host app's own refusal
    /// passes through with its note.
    @Test func dec09_remoteMic_refusals() async throws {
        for peer in [DarkoPeer(isViewOnly: true), DarkoPeer(isAgent: true)] {
            let rig = Rig("micRefused", peer: peer), mic = Mic(rig)
            mic.offer([.driverInstalled, .listeningNow])
            try await rig.startAndOpen()
            #expect(await rig.until { rig.viewer.remoteMicCaps != nil })
            #expect(rig.viewer.remoteMicCaps?.flags == .driverInstalled && rig.viewer.remoteMicCaps?.reason.isEmpty == false)
            #expect(await mic.start(1) == .notAllowed)
            mic.say(1, 0)
            await rig.idle(0.1)
            #expect(mic.starts.isEmpty && mic.heard.all.isEmpty)
            rig.end()
        }

        let rig = Rig("micLocked"), mic = Mic(rig)
        try await rig.startAndOpen()
        rig.host.screenLockChanged(true)
        #expect(await mic.start(1) == .locked)
        #expect(await rig.until { rig.viewer.remoteMicCaps?.canUse == false })
        rig.host.screenLockChanged(false)
        #expect(await rig.until { rig.viewer.remoteMicCaps?.canUse == true })
        for bad in [Mic.start(1, codec: 2), Mic.start(0),
                    DarkoRemoteMicStart(seq: 1, sessionID: 1, framesPerPacket: 512, cookie: [])!] {
            let before = mic.states.count
            #expect(rig.viewer.sendRemoteMicStart(bad))
            #expect(await rig.until { mic.states.count == before + 1 })
            #expect(mic.states.last?.status == .failed)
        }
        #expect(mic.starts.isEmpty)
        mic.answer = (.busyOtherMic, "Yeti")
        #expect(await mic.start(3) == .busyOtherMic)
        #expect(mic.states.last?.note == "Yeti" && mic.states.last?.leaseGrantedMs == 0)
        mic.say(3, 0)
        await rig.idle(0.1)
        #expect(mic.heard.all.isEmpty && mic.stops == 0, "never on")
        rig.end()

        var options = Rig.options
        options.features.remove(.remoteMic)
        let older = Rig("micNotOffered", options: options), olderMic = Mic(older)
        try await older.startAndOpen()
        #expect(!older.viewer.sendRemoteMicStart(Mic.start(1)) && !olderMic.say(1, 0) && older.viewer.remoteMicCaps == nil)
        older.sendRaw(.remoteMicStart(Mic.start(1)))
        #expect(await older.until { olderMic.states.last?.status == .disabledOnHost })
        #expect(olderMic.starts.isEmpty)
        older.end()
    }

    /// Sound stamped with an aged or missing lease is dropped, and doesn't keep the session on; the Viewer sends none
    /// while its gate is closed.
    @Test func dec09_remoteMic_staleSoundIsNeverHeard() async throws {
        let rig = Rig("micStale"), mic = Mic(rig)
        try await rig.startAndOpen()
        #expect(await mic.start(7) == .active)
        #expect(mic.say(7, 0))
        #expect(await rig.until { mic.heard.all.count == 1 })
        rig.sendRaw(.remoteMicAudio(DarkoRemoteMicAudio(sessionID: 7, seq: 1, packets: [[1]])!))
        rig.holdViewerSends()
        #expect(mic.say(7, 2), "fresh as it was said")
        await drainMain()
        rig.runQueueOnly(ms: 20)
        rig.clock.advance(ms: 5_000)
        rig.releaseViewerSends()
        await rig.idle(0.1)
        #expect(!mic.say(7, 3), "the gate has closed")
        #expect(await mic.ended(.leaseExpired))
        #expect(mic.heard.all.map(\.seq) == [0])
        rig.end()
        #expect(mic.stops == 1)
    }

    /// START requires `.inputLease` and a fresh lease stamp before switching the Mac's microphone; omitting `.inputLease`
    /// disables `.remoteMic` on both sides.
    @Test func dec09_remoteMic_startRequiresFreshInputLease() async throws {
        let rig = Rig("micStartLease"), mic = Mic(rig)
        try await rig.startAndOpen()
        // Unstamped / stale raw START is refused with `.leaseExpired` before the Host app is asked.
        rig.sendRaw(.remoteMicStart(Mic.start(7)))
        #expect(await rig.until { mic.states.last?.status == .leaseExpired })
        #expect(mic.starts.isEmpty)
        // Closed Viewer lease gate refuses to send START.
        rig.clock.advance(ms: 5_000)
        #expect(!rig.viewer.sendRemoteMicStart(Mic.start(8)))
        #expect(mic.starts.isEmpty)
        rig.end()

        var noLease = Rig.options
        noLease.features.remove(.inputLease)
        let omitted = Rig("micNoLease", options: noLease), omittedMic = Mic(omitted)
        try await omitted.startAndOpen()
        await omitted.idle(0.1)
        #expect(omitted.viewer.remoteMicCaps == nil && !omitted.viewer.sendRemoteMicStart(Mic.start(1)))
        omitted.sendRaw(.remoteMicStart(Mic.start(1)))
        #expect(await omitted.until { omittedMic.states.last?.status == .disabledOnHost })
        #expect(omittedMic.starts.isEmpty)
        omitted.end()
    }

    /// A packet arriving after the granted remote-mic lease elapsed—even with a fresh input-lease stamp and before the
    /// watchdog ticks—is dropped and permanently ends the session instead of silently reviving it.
    @Test func dec09_remoteMic_lateAudioDoesNotReviveExpiredSession() async throws {
        var options = Rig.options
        options.remoteMicPollSeconds = 60 // watchdog won't beat the late packet
        let rig = Rig("micNoRevive", options: options), mic = Mic(rig)
        try await rig.startAndOpen()
        #expect(await mic.start(7) == .active)
        #expect(mic.say(7, 0))
        #expect(await rig.until { mic.heard.all.count == 1 })
        // Keep the input lease fresh while sending no mic audio for 680 ms (> 600 ms granted mic lease).
        let leases = rig.viewer.inputLeaseCounters.leasesReceived
        for i in 1 ... 4 {
            rig.clock.advance(ms: 170)
            rig.heartbeat()
            #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == leases + i })
        }
        #expect(rig.viewer.inputLeaseOpen)
        #expect(mic.say(7, 1))
        #expect(await mic.ended(.leaseExpired))
        await rig.idle(0.1)
        #expect(mic.heard.all.map(\.seq) == [0], "late packet dropped, never revived")
        rig.end()
    }

    /// No sound for the lease granted: the session is over, for good.
    @Test func dec09_remoteMic_leaseExpires() async throws {
        let rig = Rig("micLease"), mic = Mic(rig)
        try await rig.startAndOpen()
        #expect(await mic.start(7) == .active)
        rig.clock.advance(ms: 590)
        await rig.idle(0.25)
        #expect(mic.stops == 0)
        rig.clock.advance(ms: 20)
        #expect(await mic.ended(.leaseExpired))
        #expect(mic.states.last?.sessionID == 7 && mic.starts == [7])
        await rig.idle(0.2)
        #expect(mic.stops == 1 && mic.states.count == 2, "once")
        rig.end()
    }

    /// The Mac's lock, a key made View Only (nobody else touching anything), the mode turned off, the driver gone and a
    /// microphone that failed each end it at once, and say why.
    @Test func dec09_remoteMic_theHostEndsIt() async throws {
        let viewOnly = Flag(false)
        let endings: [(String, DarkoRemoteMicStatus, (Mic) -> Void)] = [
            ("Lock", .locked, { $0.rig.host.screenLockChanged(true) }),
            ("Demoted", .notAllowed, { _ in viewOnly.value = true }),
            ("Off", .disabledOnHost, { $0.offer(.driverInstalled, mode: .off) }),
            ("Driver", .driverMissing, { $0.offer([]) }),
            ("Failed", .failed, { $0.rig.host.remoteMicFailed(note: "gone") }),
        ]
        for (name, status, ending) in endings {
            viewOnly.value = false
            let rig = Rig("mic\(name)"), mic = Mic(rig)
            rig.host.isPeerViewOnly = { _ in viewOnly.value }
            try await rig.startAndOpen()
            #expect(await mic.start(7) == .active)
            ending(mic)
            #expect(await mic.ended(status), "\(name)")
            mic.say(7, 0)
            await rig.idle(0.1)
            #expect(mic.heard.all.isEmpty && mic.stops == 1, "\(name)")
            #expect(rig.viewer.remoteMicCaps?.canUse == (name == "Driver" || name == "Failed"), "\(name)")
            rig.end()
        }
    }

    /// An app on the Mac starting and stopping to record shows on the Viewer, once per change.
    @Test func dec09_remoteMic_listeningFollowsTheMac() async throws {
        let rig = Rig("micListening"), mic = Mic(rig)
        try await rig.startAndOpen()
        #expect(await rig.until { rig.viewer.remoteMicCaps?.listeningNow == false })
        mic.offer([.driverInstalled, .listeningNow])
        mic.offer([.driverInstalled, .listeningNow])
        #expect(await rig.until { rig.viewer.remoteMicCaps?.listeningNow == true })
        mic.offer([.driverInstalled], mode: .always)
        #expect(await rig.until { rig.viewer.remoteMicCaps?.listeningNow == false && rig.viewer.remoteMicCaps?.mode == .always })
        #expect(rig.toViewer(DarkoRemoteMicCaps.sub) == 3)
        rig.end()
    }
}

extension DarkoEngineTests {
    @Test func fileDropSavesOverControlAndActsOnlyOnRequest() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("DarkoDrop", isDirectory: true)
        let rig = Rig("fileDrop", fileDropFolder: folder)
        var states: [DarkoFileState] = []
        var actions: [DarkoFileActionResult] = []
        var paths: [String] = []
        rig.viewer.onFileState = { states.append($0) }
        rig.viewer.onFileActionResult = { actions.append($0) }
        rig.host.onFileAction = { content, _ in
            guard case .path(let path) = content else { return .failed }
            paths.append(path)
            return .ok
        }
        try await rig.startAndOpen()
        defer { rig.end() }

        let chunk = [UInt8](repeating: 0x7A, count: DarkoFileChunk.maxBytes)
        try #require(rig.viewer.sendFileOffer(DarkoFileOffer(id: 1, size: 65_537, kind: .file, name: "../.notes:.txt")))
        try #require(await rig.until { states.last == DarkoFileState(id: 1, status: .receiving) })
        for offset in stride(from: 0, to: DarkoFileChunk.windowBytes, by: DarkoFileChunk.maxBytes) {
            try #require(rig.viewer.sendFileChunk(DarkoFileChunk(id: 1, offset: offset, bytes: chunk)!))
        }
        try #require(await rig.until { states.last?.received == DarkoFileChunk.windowBytes })
        try #require(rig.viewer.sendFileChunk(DarkoFileChunk(id: 1, offset: DarkoFileChunk.windowBytes, bytes: [0xAB])!))
        try #require(await rig.until { states.last?.status == .saved })
        #expect(states.map(\.received) == [0, 16_384, 32_768, 49_152, 65_536, 65_537, 65_537])
        #expect(states.last?.name == "notes.txt")
        let received = folder.appendingPathComponent("notes.txt")
        #expect(try Data(contentsOf: received) == Data(repeating: 0x7A, count: 65_536) + Data([0xAB]))
        #expect(try files.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        #expect(try files.attributesOfItem(atPath: received.path)[.posixPermissions] as? Int == 0o600)
        #expect(try received.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        #expect(paths.isEmpty)
        try #require(rig.viewer.sendFileAction(DarkoFileAction(seq: 7, id: 1, action: .copyPath)))
        try #require(await rig.until { !actions.isEmpty })
        #expect(actions == [DarkoFileActionResult(seq: 7, status: .ok)])
        #expect(paths == [HostFileDropStore.shellPath(received.path)])
        #expect(HostFileDropStore.shellPath("/test/example's photo.png") == "'/test/example'\\''s photo.png'")

        try #require(rig.viewer.sendFileOffer(DarkoFileOffer(id: 2, size: 2, kind: .file, name: "notes.txt")))
        try #require(await rig.until { states.last == DarkoFileState(id: 2, status: .receiving) })
        try #require(rig.viewer.sendFileChunk(DarkoFileChunk(id: 2, offset: 0, bytes: [0xAB])!))
        try #require(await rig.until { states.last?.id == 2 && states.last?.received == 1 })
        rig.host.screenLockChanged(true)
        try #require(await rig.until { states.last?.id == 2 && states.last?.status == .locked })
        #expect(await rig.until { (try? files.contentsOfDirectory(atPath: folder.path)) == ["notes.txt"] })
    }
}
