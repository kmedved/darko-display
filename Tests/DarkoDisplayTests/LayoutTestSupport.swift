// darko-display (MIT). What the app-hosted tests share: a session model with nothing outside the test, and a view
// rendered at a fixture size with its layout probes (`DarkoProbeView`, SessionContainer.swift) read back.
import DarkoCore
@testable import DarkoDisplay
import DuoDerived
import GlassActTransport
import LocalAuthentication
import SwiftUI
import UIKit

struct Probe: CustomStringConvertible {
    var id: String
    var frame: CGRect
    var interactive: Bool
    var description: String { "\(id) \(frame)" }
}

/// A view in its own window at `size`, with no safe area (the frames are the layout's own), or with the window's own
/// plus `safeArea` (a status bar and home indicator, say).
@MainActor
final class Rendered<Content: View> {
    let window: UIWindow
    let host: UIHostingController<Content>

    init(_ content: Content, size: CGSize, safeArea: UIEdgeInsets? = nil) {
        host = UIHostingController(rootView: content)
        if let safeArea {
            host.additionalSafeAreaInsets = safeArea
        } else {
            host.safeAreaRegions = []
        }
        // The test host's own scene (its window is empty).
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
    }

    /// Lays out, lets SwiftUI run its updates (onChange, geometry callbacks), and lays out again.
    func settle(_ rounds: Int = 6) async {
        for _ in 0..<rounds {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        host.view.layoutIfNeeded()
    }

    var probes: [Probe] {
        var out: [Probe] = []
        func walk(_ v: UIView) {
            if let p = v as? DarkoProbeView, !p.isHidden, p.window != nil, p.bounds.width > 0 || p.bounds.height > 0 {
                out.append(Probe(id: p.probeID, frame: p.convert(p.bounds, to: host.view), interactive: p.interactive))
            }
            v.subviews.forEach(walk)
        }
        walk(host.view)
        return out
    }

    func probe(_ id: String) -> Probe? { probes.first { $0.id == id } }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}

extension CGRect {
    /// Overlaps `other` by more than a hairline (shared edges don't count).
    func overlaps(_ other: CGRect) -> Bool {
        let i = intersection(other)
        return !i.isNull && i.width > 0.5 && i.height > 0.5
    }

    func approximatelyEquals(_ other: CGRect, tolerance: CGFloat = 1) -> Bool {
        abs(minX - other.minX) <= tolerance && abs(minY - other.minY) <= tolerance
            && abs(width - other.width) <= tolerance && abs(height - other.height) <= tolerance
    }
}

/// An authenticator that says no (the lock stays up) unless `accepts`, and counts the requests it refused.
@MainActor
final class RefusingAuthenticator: DeviceAuthenticator {
    var accepts = false
    private(set) var requests = 0
    func authenticate(reason: String) async -> Result<any AuthenticationContext, any Error> {
        if accepts { return .success(LAContext()) }
        requests += 1
        return .failure(LAError(.userCancel))
    }
    func refreshDevice() {}
    func canAuthenticate() -> Bool { true }
}

@MainActor
enum Fixtures {
    static let canvas = CGSize(width: 1920, height: 1080)

    /// The iPhone Duo's inner display upright, half open: the 40 pt fold band across it (crease at 475.5).
    static let laptopSize = CGSize(width: 669, height: 951)
    static let laptopFold = CGRect(x: 0, y: 455.5, width: 669, height: 40)
    /// Sideways, half open: the fold down the middle.
    static let bookSize = CGSize(width: 951, height: 669)
    static let bookFold = CGRect(x: 455.5, y: 0, width: 40, height: 669)
    /// The cover display upright.
    static let coverSize = CGSize(width: 466, height: 678)
    static let phonePortraitSize = CGSize(width: 402, height: 874)
    static let padSize = CGSize(width: 1180, height: 820)

    /// A session model and the stores it was made with.
    struct Rig {
        let model: SessionModel
        let knownHosts: KnownHosts
        let vault: MemoryPasswordVault
        let defaults: UserDefaults
    }

    /// A model with no identity, no Bonjour and no network (a dial's controller is wired but never started), over a
    /// fresh throwaway directory, pin file and defaults suite.
    static func rig(_ name: String = #function, idleDirectLinks: Bool = false,
                    microphone: (any RemoteMicCapturing)? = nil) -> Rig {
        let name = name.filter { $0.isLetter || $0.isNumber }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("darko-tests-\(name)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "darko.tests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let vault = MemoryPasswordVault()
        let knownHosts = KnownHosts(url: dir.appendingPathComponent("known_host_keys"))
        let directory = HostDirectoryModel.makeLocal(url: dir.appendingPathComponent("directory.json"))
        directory.passwordVault = vault
        directory.passwordDefaults = defaults
        let services = SessionModel.Services(loadsIdentity: false, browsesNearby: false,
                                             keepsIdleDirectLinks: idleDirectLinks, startsControllers: false,
                                             defaults: defaults, knownHosts: knownHosts, monitorsNetwork: false,
                                             vault: vault, livePictureInPicture: false, pipHub: PiPHub(),
                                             microphone: microphone)
        return Rig(model: SessionModel(directory: directory, services: services), knownHosts: knownHosts, vault: vault,
                   defaults: defaults)
    }

    static func model(_ name: String = #function, idleDirectLinks: Bool = false) -> SessionModel {
        rig(name, idleDirectLinks: idleDirectLinks).model
    }

    static func session(layout: ClientLayout, name: String = #function) -> (SessionModel, SessionPresentationModel) {
        let model = model(name)
        return (model, SessionPresentationModel(model: model, layout: layout))
    }

    static func lockedLock(name: String = #function,
                           now: @escaping () -> Date = { Date() }) -> (AppLock, RefusingAuthenticator) {
        let suite = "darko.tests.lock.\(name.filter { $0.isLetter })"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let auth = RefusingAuthenticator()
        return (AppLock(defaults: defaults, authenticator: auth, now: now), auth)
    }

    /// The lock on and already passed; it refuses from here.
    static func passedLock(name: String = #function,
                           now: @escaping () -> Date = { Date() }) async -> (AppLock, RefusingAuthenticator) {
        let (lock, auth) = lockedLock(name: name, now: now)
        auth.accepts = true
        await lock.unlock()
        auth.accepts = false
        return (lock, auth)
    }
}

extension SessionModel {
    /// The geometry this session would ask for now (nil: nothing, e.g. the cover's freeze or a single window).
    var currentGeometryRequest: GeometryRequest? {
        guard !geometryFrozen else { return nil }
        return GeometryPolicy.request(source: source, view: view, pane: pane, layout: layout,
                                      strictLossless: strictLossless)
    }
}
