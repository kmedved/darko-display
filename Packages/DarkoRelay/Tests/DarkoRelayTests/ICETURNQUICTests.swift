// darko-display (MIT). QUIC over relay-only ICE through a real TURN server (Go/DarkoICE/cmd/turnd, pion/turn on
// 127.0.0.1), for each way a viewer reaches TURN: UDP, TCP and TLS. turnd's TLS certificate is self-signed, so these
// run with the DEBUG-only `insecureTurnTLS`.
#if DEBUG
@testable import DarkoRelay
import Foundation
import GlassActTransport
import Testing

/// A running `turnd`: built once per test run from Go/DarkoICE, one process per test.
final class TURNServer: @unchecked Sendable {
    struct Info: Decodable {
        let host: String
        let udp: Int
        let tcp: Int
        let tls: Int
        let ice_servers: [String: String]
    }

    let info: Info
    private let process: Process
    private let stdin: Pipe

    static let goTool: String? = {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/go/bin", "/usr/local/bin"]
        return dirs.map { "\($0)/go" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// `go build ./cmd/turnd` into a temporary directory (Go's build cache makes repeats fast).
    static let binary: Result<URL, any Error> = Result {
        guard let go = goTool else { throw Failure("no go toolchain on PATH") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("darko-turnd-\(getpid())")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: go)
        build.arguments = ["build", "-o", out.path, "./cmd/turnd"]
        build.currentDirectoryURL = repositoryRoot.appendingPathComponent("Go/DarkoICE")
        var env = ProcessInfo.processInfo.environment
        env["GOTOOLCHAIN"] = "local"
        env["CGO_ENABLED"] = "0"
        build.environment = env
        let errors = Pipe()
        build.standardError = errors
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0 else {
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw Failure("go build ./cmd/turnd failed: \(text)")
        }
        return out
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    init() throws {
        let binary = try Self.binary.get()
        process = Process()
        process.executableURL = binary
        process.arguments = ["-exit-on-stdin-eof"]
        stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        // The first stdout line is the JSON description, printed once it listens.
        let reader = stdout.fileHandleForReading
        let line = Locked<Data?>(nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var buffer = Data()
            while !buffer.contains(0x0A) {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
            }
            line.set(buffer)
            done.signal()
        }
        guard done.wait(timeout: .now() + 20) == .success, let data = line.get(),
              let end = data.firstIndex(of: 0x0A) else {
            process.terminate()
            throw Failure("turnd printed nothing")
        }
        info = try JSONDecoder().decode(Info.self, from: data[..<end])
    }

    /// DarkoICE's `ice_servers_json` for one transport ("udp", "tcp", "tls"), as the Worker would mint it.
    func servers(_ transport: String) throws -> [ICEServer] {
        let json = try #require(info.ice_servers[transport])
        return try JSONDecoder().decode([ICEServer].self, from: Data(json.utf8))
    }

    func stop() {
        try? stdin.fileHandleForWriting.close() // -exit-on-stdin-eof
        process.terminate()
        process.waitUntilExit()
    }
}

@Suite(.serialized, .enabled(if: TURNServer.goTool != nil, "needs the Go toolchain to build Go/DarkoICE/cmd/turnd"))
struct ICETURNQUICTests {
    @Test(arguments: [("udp", PacketPathInfo.RelayProtocol.udp), ("tcp", .tcp), ("tls", .tls)])
    @MainActor func quicOverRelayOnlyICE(transport: String, expected: PacketPathInfo.RelayProtocol) async throws {
        let turn = try TURNServer()
        defer { turn.stop() }
        let servers = try turn.servers(transport)
        #expect(!servers.isEmpty)
        var options = ICESession.Options(connectTimeout: .seconds(15), relayOnly: true, includeLoopback: true,
                                         ipv4Only: true)
        options.insecureTurnTLS = true
        let h = try RelayQUICHarness(room: FakeRelayRoom(viewerICE: servers, hostICE: servers), options: options)
        defer { h.teardown() }
        #expect(await h.start())
        let dial = try await h.dial()
        defer { dial.client.cancel() }

        // Both agents relay-only: the selected pair goes through TURN over `transport`.
        #expect(dial.path.pathInfo.route == .relayed, "\(transport): \(dial.path.pathInfo)")
        #expect(dial.path.pathInfo.relayProtocol == expected)
        #expect(await eventually(20) { dial.ready.get() && h.hostReady.get() },
                "QUIC over TURN/\(transport): \(dial.client.lastFailReason)")
        guard let host = h.hostTransport.get() else { return }
        #expect(host.pathInfo.kind == .ice && host.pathInfo.isRemotePath)
        #expect(host.pathInfo.route == .relayed)
        #expect(host.pathInfo.relayProtocol == expected)
        #expect(h.attachedPaths.get().first?.selectedPair?.route == .relayed)
        #expect(RelayPathLabel.text(for: dial.client.pathInfo).hasPrefix("Internet · Relayed ("))

        // Datagrams end to end through the relay, both ways, at the 1200-byte ceiling.
        let hostDatagrams = Locked(0)
        h.serverQueue.sync { host.onDatagram = { _ in hostDatagrams.mutate { $0 += 1 } } }
        #expect(host.maxDatagramSize == 1168)
        for _ in 0..<50 { host.sendDatagram(Data(repeating: 0x5A, count: host.maxDatagramSize)) }
        for _ in 0..<50 { dial.client.sendDatagram(Data(repeating: 0xA5, count: dial.client.maxDatagramSize)) }
        let minimum = transport == "udp" ? 45 : 50 // loopback UDP rarely drops; TCP and TLS never do
        #expect(await eventually(10) { dial.datagrams.get() >= minimum && hostDatagrams.get() >= minimum },
                "\(transport): viewer got \(dial.datagrams.get()), host got \(hostDatagrams.get())")
        host.sendControl(Data("relayed".utf8))
        #expect(await eventually { dial.control.get().contains(Data("relayed".utf8)) })

        // An intentional end revokes the session's TURN credentials.
        let sid = try #require(dial.session.sid)
        dial.client.cancel()
        #expect(await eventually { await h.room.byes.contains(sid) })
    }
}
#endif
