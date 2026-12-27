import DarkoRelay
import DarkoSync
import GlassActTransport
import GlassActWire

/// The foreground menu and background shortcuts use the same saved key and direct routes.
@MainActor
enum MacPower {
    struct Result {
        var done: Bool
        var message: String
    }

    static let identityName = "viewer-identity"

    /// SwiftUI and the app lock need not be up for an intent to read this device's saved Macs.
    static func savedMacs() -> [HostRecordV1] {
        (try? LocalHostDirectory().hosts) ?? []
    }

    static func name(_ mac: HostRecordV1) -> String { mac.name.isEmpty ? "Mac" : mac.name }

    static func send(_ command: MacCommand, to mac: HostRecordV1, network: NetworkSnapshot? = nil) async -> Result {
        let name = name(mac)
        let unreachable = Result(done: false, message: "Couldn't reach \(name). It may be asleep or on another network.")
        let directory = AppPaths.dataDirectory
        guard let identity = (try? QUICIdentity.existingForApp(directory: directory, name: identityName))?.identity else {
            return unreachable
        }

        let pins = KnownHosts.shared(url: directory.appendingPathComponent(IdentityFiles.knownHosts))
        let direct = HostDialOrder.ordered(mac.addrs, lastWorking: nil, onLink: { _ in false }).filter { address in
            let pin = pins.fingerprint(host: address.host, port: address.port)
            if case .keyChanged = HostDirectoryRules.checkPin(localFingerprint: pin, directoryFingerprint: mac.fp) {
                return false
            }
            return true
        }
        let addresses = ConnectionPathSelector.reachable(direct, on: network).map { ($0.host, $0.port) }
        let outcome = await withCheckedContinuation { continuation in
            CommandClient.send(command, to: addresses, pinnedFingerprint: mac.fp, identity: identity) {
                continuation.resume(returning: $0)
            }
        }
        switch outcome {
        case .answer(.ok):
            return Result(done: true, message: command == .lock ? "\(name) is locked." : "\(name) is going to sleep.")
        case .unreachable: return unreachable
        case .answer(.notAllowed): return Result(done: false, message: "This device can only watch \(name).")
        case .unsupported: return Result(done: false, message: "Update Darko Host on \(name) to use this.")
        case .answer(.failed), .answer(.unknownCommand):
            return Result(done: false, message: "\(name) couldn't do that.")
        case .failed:
            // Sent, and the answer never came.
            return Result(done: false, message: "\(name) didn't confirm. It may have worked.")
        }
    }
}
