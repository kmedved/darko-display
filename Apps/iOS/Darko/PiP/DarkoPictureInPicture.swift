// darko-display (MIT). One session window's Picture in Picture: `PiPPolicy` decides, this glue carries it out through
// AVKit. iOS starts it as the person leaves the app (`canStartPictureInPictureAutomaticallyFromInline`); Darko itself
// never does in a release build. Behaviour is modelled on Sill's rules, with no Sill code.
import AVFoundation
import AVKit
import DarkoAudioPlayout
import DarkoCore
import Foundation
import os
import UIKit

/// AVKit's controller as this glue uses it (a fake in tests).
@MainActor
protocol PiPControlling: AnyObject {
    var canStartPictureInPictureAutomaticallyFromInline: Bool { get set }
    func startPictureInPicture()
    func stopPictureInPicture()
    func invalidatePlaybackState()
}

extension AVPictureInPictureController: PiPControlling {}

@MainActor
final class DarkoPictureInPicture: NSObject {
    /// The session's side of `PiPPolicy.Session`.
    struct Conditions: Equatable {
        var connected = false
        var streaming = false
        var pictureCame = false
        var covered = false
    }

    /// App Lock as Picture in Picture needs it (`RootRouter` hands in the window's `AppLock`).
    struct AppLockInfo {
        var required = false
        var relockSeconds: TimeInterval = 0
        var locked = false
        var backgroundedAt: Date?
        /// `AppLock.shouldLock(…)` now.
        var due = false
    }

    /// The setting (Connect screen's settings sheet).
    static let settingKey = "darko.pictureInPicture"

    static func isSwitchOn(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: settingKey) as? Bool ?? PiPPolicy.defaultOn
    }

    /// The setting in this window's defaults (the settings sheet's switch).
    var switchOn: Bool { Self.isSwitchOn(defaults) }

    /// The settings sheet's switch: saved, and every window looks again.
    func setSwitch(_ on: Bool) {
        defaults.set(on, forKey: Self.settingKey)
        hub.settingChanged()
    }

    private static let log = Logger(subsystem: "app.darko-display.viewer", category: "pip")

    // MARK: Hooks (set once by the session model and the window)

    var conditions: () -> Conditions = { Conditions() }
    var appLock: () -> AppLockInfo = { AppLockInfo() }
    /// Lock the window's App Lock now (`AppLock.lockNow()`).
    var lockApp: () -> Void = {}
    /// Picture in Picture's state changed (`SessionModel.pipChanged(from:to:)`).
    var onChange: ((PiPPolicy.State, PiPPolicy.State) -> Void)?
    /// AVKit's controller for the canvas's layer (tests: a fake). Nil: none can be made.
    var makeController: (DarkoPictureInPicture) -> PiPControlling? = { owner in owner.makeAVKitController() }
    /// The audio session's hold (`PictureInPictureSessionHold`); tests inject a recorder.
    var requestSessionHold: (Bool) -> Void
    /// `AudioOutput.preparePictureInPictureCategory()` before AVKit's controller is made.
    var prepareCategory: () -> Void = { AudioOutput.preparePictureInPictureCategory() }
    /// The clock (seconds since the reference date, as App Lock's `backgroundedAt`).
    var now: () -> Date = Date.init

    // MARK: State

    private(set) var lifecycle = PiPPolicy.Lifecycle()
    var state: PiPPolicy.State { lifecycle.state }
    /// iOS may take this window's picture as the person leaves the app.
    private(set) var offered = false
    /// This window qualifies (whether or not it is the chosen one).
    private(set) var qualifies = false
    /// The window's scene is foreground-active.
    private(set) var sceneForegroundActive = true
    private(set) var lastUsedAt: TimeInterval?
    /// The device supports Picture in Picture (`-DarkoPiPSupported 1` says so in DEBUG; tests set it).
    var supported: Bool
    private(set) var controller: PiPControlling?
    private(set) var feeder: PiPFrameFeeder?
    private weak var canvas: CanvasView?
    private let hub: PiPHub
    private let defaults: UserDefaults
    private var hold = PictureInPictureHold(foregroundActive: true)
    private var lookTimer: Task<Void, Never>?
    private var holdTimer: Task<Void, Never>?
    private var startCheck: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var sceneObservers: [NSObjectProtocol] = []
    private weak var observedScene: UIWindowScene?
    /// App Lock locked: nothing is offered or fed until it opens.
    private var appLocked = false
    /// The session covers the picture (`Conditions.covered`): nothing is fed until it is uncovered.
    private(set) var covered = false
    /// Frames are refused: App Lock is locked or the session covers the picture.
    private var feederLocked: Bool { appLocked || covered }
    #if DEBUG
    private var debugStartScheduled = false
    #endif

    /// `live`: AVKit, the audio session and the system's notifications; false for tests (nothing outside the
    /// object is touched, `supported` is true and the controller comes from `makeController`).
    init(hub: PiPHub = .shared, defaults: UserDefaults = .standard, live: Bool = true) {
        self.hub = hub
        self.defaults = defaults
        if live {
            let sessionHold = PictureInPictureSessionHold()
            requestSessionHold = { sessionHold.request($0) }
            var supported = AVPictureInPictureController.isPictureInPictureSupported()
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "DarkoPiPSupported") { supported = true }
            #endif
            self.supported = supported
        } else {
            requestSessionHold = { _ in }
            supported = true
        }
        super.init()
        hub.register(self)
        if live { observeSystem() }
    }

    isolated deinit {
        for o in observers + sceneObservers { NotificationCenter.default.removeObserver(o) }
        // The session hold gives the audio session back as it goes.
        hub.unregister(self)
    }

    // MARK: Canvas

    /// The window's canvas: its layer, feeder and scene.
    func attach(canvas: CanvasView) {
        guard self.canvas !== canvas else { return }
        if let old = self.canvas { detach(canvas: old) }
        self.canvas = canvas
        attach(feeder: canvas.pipFeeder())
        sceneChanged(canvas.pipScene)
        refresh()
        applyCadence()
    }

    /// The AVKit controller belongs to this canvas's layer and cannot follow a replacement layer.
    func detach(canvas: CanvasView) {
        guard self.canvas === canvas else { return }
        canvas.setPiPTee(false)
        canvas.setPiPPump(false, fps: 0)
        feeder?.setLocked(true)
        feeder?.flushAndRemoveImage()
        feeder = nil
        self.canvas = nil
        sceneChanged(nil)
        (controller as? AVPictureInPictureController)?.delegate = nil
        end(.sessionEnded)
        if state.active { didStop() }
        controller = nil
    }

    /// The canvas's feeder (tests: one with an injected renderer, no canvas).
    func attach(feeder: PiPFrameFeeder) {
        self.feeder = feeder
        feeder.setLocked(feederLocked)
    }

    /// The canvas moved to another window scene (or out of one).
    func sceneChanged(_ scene: UIWindowScene?) {
        guard scene !== observedScene else { return }
        for o in sceneObservers { NotificationCenter.default.removeObserver(o) }
        sceneObservers = []
        observedScene = scene
        guard let scene else { return }
        let center = NotificationCenter.default
        sceneObservers.append(center.addObserver(forName: UIScene.didActivateNotification, object: scene,
                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSceneForegroundActive(true) }
        })
        sceneObservers.append(center.addObserver(forName: UIScene.willDeactivateNotification, object: scene,
                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSceneForegroundActive(false) }
        })
        setSceneForegroundActive(scene.activationState == .foregroundActive)
    }

    // MARK: Events from the session and the window

    /// Look again at whether this window is offered (the session, the setting or App Lock changed).
    func refresh() {
        let c = conditions()
        coverChanged(c.covered)
        let lock = appLock()
        let appLockOK = !appLocked && !lock.locked
            && PiPPolicy.allowedByAppLock(required: lock.required, relockSeconds: lock.relockSeconds)
        let session = PiPPolicy.Session(switchOn: Self.isSwitchOn(defaults), supported: supported,
                                        connected: c.connected, streaming: c.streaming, pictureCame: c.pictureCame,
                                        covered: c.covered, appLockOK: appLockOK)
        qualifies = session.qualifies && (canvas != nil || feeder != nil)
        hub.recompute()
    }

    /// The session covered the picture (the Mac's screen locked, a notice, the window picker) or uncovered it.
    /// Covering stops an active Picture in Picture and erases its window at once (a device-lock ending: the picture
    /// behind it must never show), and the feeder refuses frames until it is uncovered.
    private func coverChanged(_ now: Bool) {
        guard now != covered else { return }
        covered = now
        feeder?.setLocked(feederLocked)
        if now { end(.deviceLocked) }
    }

    /// The window's scene became foreground-active (`didActivate`) or left (`willDeactivate`).
    func setSceneForegroundActive(_ on: Bool) {
        let t = now().timeIntervalSinceReferenceDate
        guard on != sceneForegroundActive else {
            if on { lastUsedAt = t }
            return
        }
        sceneForegroundActive = on
        applyHold(hold.setForegroundActive(on, at: t))
        if on {
            lastUsedAt = t
            feeder?.setBlockAfter(nil)
            perform(lifecycle.setLease(until: nil, now: t))
            end(.backInFront)
        }
        refresh()
        applyCadence()
    }

    /// The app went to the background (`SessionModel.didEnterBackground`, before anything else there): App Lock's
    /// lease starts, so Picture in Picture is gone before a relock comes due.
    func appDidEnterBackground() {
        if sceneForegroundActive { setSceneForegroundActive(false) }
        let lock = appLock()
        let t = now()
        let deadline = PiPPolicy.leaseDeadline(backgroundedAt: lock.backgroundedAt ?? t, required: lock.required,
                                               relockSeconds: lock.relockSeconds)
        feeder?.setBlockAfter(deadline)
        perform(lifecycle.setLease(until: deadline?.timeIntervalSinceReferenceDate,
                                   now: t.timeIntervalSinceReferenceDate))
        if let deadline, deadline <= t { erase() }
    }

    /// App Lock locked or opened (`SessionModel.setLocked`). Locking stops Picture in Picture and erases its window
    /// before anything else.
    func setAppLocked(_ locked: Bool) {
        appLocked = locked
        feeder?.setLocked(feederLocked)
        if locked { end(.appLockLocked) } else { refresh() }
    }

    /// One of Darko's endings (the session ended, back in front, …): stops Picture in Picture when `PiPPolicy`
    /// says so. App Lock's and the device's endings erase the PiP window at once, active or not.
    func end(_ ending: PiPPolicy.Ending) {
        eraseIfLocked(ending)
        let endsHold = ending == .sessionEnded || ending == .appLockLocked
        if endsHold { applyHold(hold.end(at: now().timeIntervalSinceReferenceDate)) }
        perform(lifecycle.ending(ending))
        if endsHold { refresh() }
    }

    // MARK: AVKit's events (the delegate shims below, and tests)

    func willStart() {
        let old = state
        perform(lifecycle.willStart())
        applyHold(hold.setPictureInPicture(active: true, at: now().timeIntervalSinceReferenceDate))
        changed(from: old)
    }

    func didStart() {
        controller?.invalidatePlaybackState()
        // iOS may bring Darko forward as it starts (the person came straight back): stop it then.
        startCheck?.cancel()
        startCheck = after(PiPPolicy.endSettle) { [weak self] in
            guard let self, self.state.active else { return }
            if self.sceneForegroundActive || self.observedScene?.activationState == .foregroundActive {
                self.end(.backInFront)
            }
        }
    }

    func failedToStart(_ message: String) {
        Self.log.info("pip: failed to start: \(message, privacy: .public)")
        didStop()
    }

    func didStop() {
        let old = state
        startCheck?.cancel()
        perform(lifecycle.ended())
        applyHold(hold.setPictureInPicture(active: false, at: now().timeIntervalSinceReferenceDate))
        changed(from: old)
    }

    func setPlaying(_ playing: Bool) {
        let old = state
        perform(lifecycle.setPlaying(playing, now: now().timeIntervalSinceReferenceDate))
        changed(from: old)
    }

    /// AVKit's restore (the PiP window's return button), answered through `completion`. With App Lock due (or locked)
    /// the app locks and the feeder refuses every frame before this returns; AVKit is answered only once the renderer
    /// has taken the picture away, so it never animates a desktop frame back into the locked app. Otherwise at once.
    func restoreUserInterface(completion: @escaping @MainActor (Bool) -> Void) {
        let lock = appLock()
        guard lock.due || lock.locked else {
            completion(true)
            return
        }
        lockApp()
        setAppLocked(true)
        let feeder = feeder
        Task { @MainActor in
            await feeder?.flushAndRemoveImage()
            completion(true)
        }
    }

    /// The pause or lease timer.
    func tick() {
        perform(lifecycle.tick(now: now().timeIntervalSinceReferenceDate))
    }

    // MARK: Private

    private func changed(from old: PiPPolicy.State) {
        applyCadence()
        if old != state { onChange?(old, state) }
    }

    /// The hub's choice: offered or not.
    func applyOffer(chosen: Bool) {
        let now = qualifies && chosen
        guard now != offered || (now && controller == nil) else { return }
        offered = now
        if offered, controller == nil {
            prepareCategory()
            controller = makeController(self)
        }
        controller?.canStartPictureInPictureAutomaticallyFromInline = offered
        applyHold(hold.setOffered(offered, at: self.now().timeIntervalSinceReferenceDate))
        applyCadence()
        #if DEBUG
        scheduleDebugStart()
        #endif
    }

    /// The tee, the pump and the feeder's cadence for where Picture in Picture is.
    private func applyCadence() {
        guard let canvas else { return }
        let info = ProcessInfo.processInfo
        // Offered in front: a current frame for the start's animation, at 4 Hz at most. Full rate on the way out.
        let cadence = PiPPolicy.cadence(
            offeredOnly: !state.active && sceneForegroundActive, frameBytes: canvas.pipFrameBytes,
            lowPower: info.isLowPowerModeEnabled,
            thermalSerious: info.thermalState == .serious || info.thermalState == .critical)
        feeder?.setCadence(cadence)
        canvas.setPiPTee(!state.active && offered)
        canvas.setPiPPump(state.active && !state.paused, fps: cadence.fps)
    }

    private func erase() {
        feeder?.flushAndRemoveImage()
    }

    /// An ending that locks something leaves no picture of the Mac in the PiP window.
    private func eraseIfLocked(_ ending: PiPPolicy.Ending) {
        switch ending {
        case .appLockLocked, .appLockLease, .deviceLocked: erase()
        case .sessionEnded, .backInFront, .pausedTooLong: break
        }
    }

    private func perform(_ e: PiPPolicy.Lifecycle.Effects) {
        if let stop = e.stop {
            Self.log.info("pip: stop (\(String(describing: stop), privacy: .public))")
            eraseIfLocked(stop)
            controller?.stopPictureInPicture()
        }
        if e.invalidate { controller?.invalidatePlaybackState() }
        // An effect without a look leaves a running one alone while active (the lease, a pause's limit).
        guard e.lookAt != nil || e.stop != nil || !state.active else { return }
        lookTimer?.cancel()
        if let at = e.lookAt {
            lookTimer = after(at - now().timeIntervalSinceReferenceDate) { [weak self] in self?.tick() }
        }
    }

    private func applyHold(_ change: Bool?) {
        if let change { requestSessionHold(change) }
        holdTimer?.cancel()
        guard let ends = hold.settleEnds else { return }
        holdTimer = after(ends - now().timeIntervalSinceReferenceDate) { [weak self] in
            guard let self else { return }
            self.applyHold(self.hold.tick(at: self.now().timeIntervalSinceReferenceDate))
        }
    }

    private func observeSystem() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.feeder?.setBlockAfter(.distantPast)
                self.end(.deviceLocked)
            }
        })
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyCadence() }
            })
        }
    }

    /// AVKit's controller over the canvas's layer: linear playback (no skip buttons), Darko as both delegates.
    func makeAVKitController() -> PiPControlling? {
        guard let canvas else { return nil }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: canvas.pipLayer,
                                                                playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: source)
        c.delegate = self
        c.requiresLinearPlayback = true
        return c
    }

    #if DEBUG
    /// `-DarkoPiPStartAt <seconds>`: start Picture in Picture that long after the first offer (UI tests and device
    /// checks; never in a release build).
    private func scheduleDebugStart() {
        let delay = UserDefaults.standard.double(forKey: "DarkoPiPStartAt")
        guard offered, delay > 0, !debugStartScheduled else { return }
        debugStartScheduled = true
        after(delay) { [weak self] in
            guard let self, self.offered, !self.state.active else { return }
            self.controller?.startPictureInPicture()
        }
    }
    #endif
}

// MARK: - AVKit's delegates (main thread; AVKit's protocols aren't actor-annotated)

/// AVKit's completion handlers, called back on main.
private struct PiPCompletion: @unchecked Sendable {
    let call: (Bool) -> Void
}

extension DarkoPictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        let id = ObjectIdentifier(c)
        MainActor.assumeIsolated { if controller.map(ObjectIdentifier.init) == id { willStart() } }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        let id = ObjectIdentifier(c)
        MainActor.assumeIsolated { if controller.map(ObjectIdentifier.init) == id { didStart() } }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: any Error) {
        let id = ObjectIdentifier(c)
        let message = error.localizedDescription
        MainActor.assumeIsolated { if controller.map(ObjectIdentifier.init) == id { failedToStart(message) } }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        let id = ObjectIdentifier(c)
        MainActor.assumeIsolated { if controller.map(ObjectIdentifier.init) == id { didStop() } }
    }

    nonisolated func pictureInPictureController(
        _ c: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // Locked at once and erased (when App Lock is due) before AVKit hears back.
        let id = ObjectIdentifier(c)
        let done = PiPCompletion(call: completionHandler)
        MainActor.assumeIsolated {
            guard controller.map(ObjectIdentifier.init) == id else { return done.call(false) }
            restoreUserInterface { done.call($0) }
        }
    }
}

extension DarkoPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        let id = ObjectIdentifier(c)
        MainActor.assumeIsolated { if controller.map(ObjectIdentifier.init) == id { setPlaying(playing) } }
    }

    /// A live stream: from zero, without end (a start of −∞ costs a lot of CPU from iOS 16.1).
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { state.paused }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    /// Linear playback has no skip buttons; answer at once anyway.
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ c: AVPictureInPictureController
    ) -> Bool {
        false
    }
}

// MARK: - The choice among windows

/// Every session window's Picture in Picture: of the foreground windows that qualify, the one used last is offered
/// (`PiPPolicy.chooseWindow`, Sill's `PictureInPictureHub.chosen` rule).
@MainActor
final class PiPHub {
    static let shared = PiPHub()

    private struct Member {
        weak var pip: DarkoPictureInPicture?
        let id: ObjectIdentifier
    }

    private var members: [Member] = []
    private(set) var chosen: ObjectIdentifier?

    init() {}

    func register(_ pip: DarkoPictureInPicture) {
        members.removeAll { $0.pip == nil || $0.id == ObjectIdentifier(pip) }
        members.append(Member(pip: pip, id: ObjectIdentifier(pip)))
    }

    func unregister(_ pip: DarkoPictureInPicture) {
        let id = ObjectIdentifier(pip)
        members.removeAll { $0.pip == nil || $0.id == id }
        if chosen == id { chosen = nil }
    }

    /// Choose again and tell every window whether it is offered.
    func recompute() {
        members.removeAll { $0.pip == nil }
        let windows = members.compactMap { m -> PiPPolicy.Window<ObjectIdentifier>? in
            guard let p = m.pip else { return nil }
            return PiPPolicy.Window(id: m.id, foregroundActive: p.sceneForegroundActive, qualifies: p.qualifies,
                                    lastUsedAt: p.lastUsedAt)
        }
        chosen = PiPPolicy.chooseWindow(windows, previous: chosen)
        for m in members { m.pip?.applyOffer(chosen: m.id == chosen) }
    }

    /// The setting changed (Connect screen).
    func settingChanged() {
        for m in members { m.pip?.refresh() }
    }
}
