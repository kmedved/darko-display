// darko-display (MIT). Rendering a view at a fixture size in the test host, and reading the layout probes
// (`DarkoProbeView`, SessionContainer.swift) back in the hosting view's points.
import DarkoCore
@testable import DarkoDisplay
import DuoDerived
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

/// An authenticator that always says no (the lock stays up), and counts the requests.
@MainActor
final class RefusingAuthenticator: DeviceAuthenticator {
    private(set) var requests = 0
    func authenticate(reason: String) async -> Result<any AuthenticationContext, any Error> {
        requests += 1
        return .failure(LAError(.userCancel))
    }
    func refreshDevice() {}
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

    static func model(_ name: String = #function) -> SessionModel {
        SessionModel.testing(name: name.filter { $0.isLetter || $0.isNumber })
    }

    static func session(layout: ClientLayout, name: String = #function) -> (SessionModel, SessionPresentationModel) {
        let model = model(name)
        return (model, SessionPresentationModel(model: model, layout: layout))
    }

    static func lockedLock(name: String = #function) -> (AppLock, RefusingAuthenticator) {
        let suite = "darko.tests.lock.\(name.filter { $0.isLetter })"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let auth = RefusingAuthenticator()
        return (AppLock(defaults: defaults, authenticator: auth), auth)
    }
}
