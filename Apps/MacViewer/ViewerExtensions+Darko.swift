// Darko Viewer's extensions (vendor/glassact Apps/Viewer/ViewerExtensionPoint.swift). Compiled in place of
// upstream's ViewerExtensions+Default.swift, which returns none.

import AppKit
import DarkoCore
import DarkoViewerEngine
import GlassActCore
import GlassActSession
import GlassActTransport
import Observation
import SwiftUI

@MainActor
func makeViewerExtensions() -> [any ViewerExtension] { [DarkoViewerExtension()] }

/// darko-display on the Mac Viewer: the fidelity mode and the Mac's sound (`DarkoViewerSession`, attached to each
/// dial before it starts), their settings and View menu items, and the host directory in the connect window.
@MainActor
final class DarkoViewerExtension: ViewerExtension {
    let settings: DarkoViewerSettings
    let directory: HostDirectoryModel
    private var session: DarkoViewerSession { settings.session }
    /// The dial in progress, from `sessionWillStart` to `sessionDidEnd`.
    private var dial: (controller: ViewerController, host: String, port: UInt16)?
    /// Bumped at every dial's start and end: a HELLO watch for an older dial is dropped.
    private var dialGeneration = 0
    private lazy var menu = DarkoViewMenu(settings: settings)

    init() {
        settings = DarkoViewerSettings()
        directory = HostDirectoryModel()
        session.onLog = { line in
            print("darko-viewer: \(line)")
            SessionLog.shared.text("darko", line)
        }
    }

    func viewerDidLaunch(_ app: any ViewerAppControls) {
        directory.start(app: app)
    }

    func connectSection() -> AnyView? {
        AnyView(CloudHostsSection(model: directory))
    }

    func settingsPictureSection() -> AnyView? {
        AnyView(DarkoPictureSettings(settings: settings))
    }

    func viewMenuItems() -> [NSMenuItem] {
        menu.items()
    }

    /// Strict Lossless against a stock Glass Act Host offers no video, so that Host sends lossless tiles only. Which
    /// Hosts are stock is remembered per address from their HELLOs; an address not seen yet is dialed as a darko
    /// Host, and the session asks for a reconnect if it turns out stock.
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders {
        let known = settings.hostSpeaksDarko(host: host, port: port)
        return session.videoDecoders(base: decoders, knownStockHost: known.map { !$0 } ?? false)
    }

    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16) {
        // Before `start()`: the engine's HELLO hook carries the mode and the sound ahead of HELLO_OK.
        session.attach(to: controller)
        dialGeneration += 1
        dial = (controller, host, port)
        watchForHello(generation: dialGeneration)
    }

    func sessionDidEnd() {
        dialGeneration += 1
        dial = nil
        session.detach()
    }

    // MARK: The Host's HELLO

    /// Waits for the Host's HELLO on this dial (`hostCapsKnown`): the TLS handshake proved the key by then.
    private func watchForHello(generation: Int) {
        withObservationTracking {
            _ = session.hostCapsKnown
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.helloStateChanged(generation: generation) }
            }
        }
    }

    private func helloStateChanged(generation: Int) {
        guard generation == dialGeneration, let dial else { return }
        guard session.hostCapsKnown else { return watchForHello(generation: generation) }
        settings.noteHost(host: dial.host, port: dial.port, speaksDarko: session.hostSupportsDarko)
        if let fingerprint = dial.controller.observedHostFingerprint {
            directory.sessionVerified(host: dial.host, port: dial.port, fingerprint: fingerprint)
        }
    }
}

// MARK: - Settings

/// darko-display's Viewer settings, persisted in the user defaults and applied to the session live: a change while
/// connected reaches a darko Host at once (`FIDELITY_SET` / `AUDIO_SET`).
@MainActor
@Observable
final class DarkoViewerSettings {
    let session: DarkoViewerSession
    private let defaults: UserDefaults

    private enum Key {
        static let fidelityMode = "darko.viewer.fidelityMode"
        static let compressedParams = "darko.viewer.compressedParams"
        static let audioEnabled = "darko.viewer.audioEnabled"
        static let audioSource = "darko.viewer.audioSource"
        static let audioMuted = "darko.viewer.audioMuted"
        static let hostSpeaksDarko = "darko.viewer.hostSpeaksDarko"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let mode = (defaults.object(forKey: Key.fidelityMode) as? Int).flatMap { UInt8(exactly: $0) }
            .flatMap(FidelityMode.init(rawValue:)) ?? .default
        let params = defaults.data(forKey: Key.compressedParams)
            .flatMap { try? JSONDecoder().decode(CompressedParams.self, from: $0) } ?? .automatic
        let source = (defaults.object(forKey: Key.audioSource) as? Int).flatMap { UInt8(exactly: $0) }
            .flatMap(AudioRequestSource.init(rawValue:)) ?? .followSharedContent
        // AV1 is the Viewer's own setting (Settings › Use AV1 video), offered on every dial when it is on; the
        // stock-host fallback never asks to redial for it.
        session = DarkoViewerSession(fidelityMode: mode, compressedParams: params,
                                     audioEnabled: defaults.object(forKey: Key.audioEnabled) as? Bool ?? true,
                                     audioSource: source, av1Available: false)
        session.audioMuted = defaults.bool(forKey: Key.audioMuted)
    }

    var fidelityMode: FidelityMode {
        get { session.fidelityMode }
        set {
            session.fidelityMode = newValue
            defaults.set(Int(newValue.rawValue), forKey: Key.fidelityMode)
        }
    }

    /// Compressed mode's caps. Automatic until measured presets ship (engine blueprint §4e); stored so a tuned
    /// value survives relaunch.
    var compressedParams: CompressedParams {
        get { session.compressedParams }
        set {
            session.compressedParams = newValue
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.compressedParams)
        }
    }

    var audioEnabled: Bool {
        get { session.audioEnabled }
        set {
            session.audioEnabled = newValue
            defaults.set(newValue, forKey: Key.audioEnabled)
        }
    }

    var audioSource: AudioRequestSource {
        get { session.audioSource }
        set {
            session.audioSource = newValue
            defaults.set(Int(newValue.rawValue), forKey: Key.audioSource)
        }
    }

    /// Local only: the Host keeps sending, so unmuting is instant.
    var audioMuted: Bool {
        get { session.audioMuted }
        set {
            session.audioMuted = newValue
            defaults.set(newValue, forKey: Key.audioMuted)
        }
    }

    /// What the Host at an address said at its last HELLO: true for darko-display's extension, false for a stock
    /// Glass Act Host, nil when never seen.
    func hostSpeaksDarko(host: String, port: UInt16) -> Bool? {
        defaults.dictionary(forKey: Key.hostSpeaksDarko)?[KnownHosts.key(host: host, port: port)] as? Bool
    }

    func noteHost(host: String, port: UInt16, speaksDarko: Bool) {
        var known = defaults.dictionary(forKey: Key.hostSpeaksDarko) ?? [:]
        let key = KnownHosts.key(host: host, port: port)
        guard known[key] as? Bool != speaksDarko else { return }
        known[key] = speaksDarko
        defaults.set(known, forKey: Key.hostSpeaksDarko)
    }
}

// MARK: - Settings › Picture

/// The rows at the end of Settings › Picture: the fidelity mode and the sound.
struct DarkoPictureSettings: View {
    let settings: DarkoViewerSettings

    var body: some View {
        FidelityPicker(settings: settings)
        AudioSettingsRows(settings: settings)
    }
}
