// darko-display (MIT). Test helpers shared by DarkoDirectTests and DarkoRelayTests. No app links this.
import Foundation
import GlassActTransport
public import Network
public import Security

/// A value behind a lock, for counters and boxes shared with callback queues.
public final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    public init(_ value: Value) { self.value = value }
    public func get() -> Value { lock.withLock { value } }
    public func set(_ newValue: Value) { lock.withLock { value = newValue } }
    public func mutate<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

/// Polls `condition` (on the caller's actor) until it holds or `seconds` pass.
public func eventually(_ seconds: Double = 10, isolation: isolated (any Actor)? = #isolation,
                       _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// A Glass Act identity, as the apps make them (PKCS#12, memory-only import).
public func makeIdentity(_ name: String) throws -> (identity: SecIdentity, fingerprint: String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("darko-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let identity = try QUICIdentity.loadOrCreate(directory: dir, name: name, commonName: "darko-test")
    return (identity, try QUICIdentity.fingerprint(of: identity))
}

/// lo0, as Network.framework reports it: a `LinkCandidate` pins its dial to an `NWInterface`, which has no public
/// initializer.
public func loopbackInterface() async -> NWInterface? {
    let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
    let pending = Locked<CheckedContinuation<NWInterface?, Never>?>(nil)
    return await withCheckedContinuation { continuation in
        pending.set(continuation)
        monitor.pathUpdateHandler = { path in
            guard let continuation = pending.mutate({ c in defer { c = nil }; return c }) else { return }
            monitor.cancel()
            continuation.resume(returning: path.availableInterfaces.first { $0.type == .loopback })
        }
        monitor.start(queue: DispatchQueue(label: "test.loopback.monitor"))
    }
}
