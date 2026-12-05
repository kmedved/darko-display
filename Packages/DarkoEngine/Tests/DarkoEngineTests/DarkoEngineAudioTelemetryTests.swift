import Foundation
import Testing
import os
import DarkoCore
import DarkoAudioHost
import DarkoHostEngine
import DarkoViewerEngine

// The Host's audio line (`DarkoHostSession.audioTelemetry`): the audio pipeline's counters since the last line, at
// the Host's telemetry cadence, while the Mac's sound goes. In the same serialized suite as M1–M3.
extension DarkoEngineTests {
    @Test func audioTelemetry_line() {
        var before = AudioPipeline.Counters()
        var now = before
        #expect(DarkoHostSession.audioTelemetry(now, since: before) == nil, "no sound: no line")
        now.packetsOut = 100
        #expect(DarkoHostSession.audioTelemetry(now, since: before) == "darko: audio out 100", "sound: the packets, no dtx field")
        before = now
        now.packetsOut += 3
        now.packetsSuppressed = 197
        now.keepalives = 2
        now.silences = 1
        #expect(DarkoHostSession.audioTelemetry(now, since: before)
                == "darko: audio out 3 · dtx held 197, keepalives 2, silences 1, resumes 0", "a silence begins: deltas only")
        before = now
        now.packetsSuppressed += 100
        #expect(DarkoHostSession.audioTelemetry(now, since: before)
                == "darko: audio out 0 · dtx held 100, keepalives 0, silences 0, resumes 0", "held back only, between keepalives")
        before = now
        now.packetsOut += 52
        now.packetsSuppressed += 40
        now.keepalives += 1
        now.resumes = 1
        #expect(DarkoHostSession.audioTelemetry(now, since: before)
                == "darko: audio out 52 · dtx held 40, keepalives 1, silences 0, resumes 1", "the sound comes back")
    }

    /// A live session with the test tone (never silent): the line comes at its cadence, packets only.
    @Test func audioTelemetry_loggedAtItsCadence() async {
        let queue = DispatchQueue(label: "test.engine.audio.telemetry")
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: RecordingPlayback())
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: false) }
        let stream = TestDarkoStream { [weak viewer] data in viewer?.receiveDarkoStream(data, arrivalUS: HostClock.nowUS) }
        var options = DarkoHostSession.Options.forTests
        options.audioTelemetrySeconds = 0.3
        let host = DarkoHostSession(encodeQueue: pair.queue, options: options, makeAudioSource: { _, _, queue in
            .source(SyntheticAudio(queue: queue, environment: [:], isolatedStarts: true), line: "Audio: the test tone (test).")
        })
        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        host.onLog = { line in log.withLock { $0.append(line) } }
        host.sessionBegan(darkoStream: stream, peer: DarkoPeer())
        pair.queue.sync { host.configure(engine: pair.host, darkoStream: stream) { _ in } }
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        let audioLines = { log.withLock { $0.filter { $0.hasPrefix("darko: audio out ") } } }
        let logged = await waitUntil(pair, timeout: 20) { audioLines().count >= 2 }
        #expect(logged, "audio lines at 0.3 s: \(audioLines())")
        let lines = audioLines()
        #expect(lines.allSatisfy { !$0.contains("dtx") }, "the tone never falls silent: \(lines)")
        #expect(lines.dropFirst().allSatisfy { ($0.split(separator: " ").last.flatMap { Int($0) } ?? 0) > 0 }, "packets in each")
        viewer.detach()
        host.sessionEnded()
    }
}
