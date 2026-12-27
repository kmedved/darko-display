// darko-display (MIT). Dictation into Compose & Send with Apple's on-device speech models (`SpeechAnalyzer` +
// `SpeechTranscriber`): the microphone's sound stays on this device, and the system owns the models (one it doesn't
// have yet is downloaded by the system, never bundled here). Any dictation keyboard works in the same field without
// this.
import AVFAudio
import AVFoundation
import Observation
import Speech

@MainActor @Observable
final class OnDeviceDictationEngine {
    enum State: Equatable {
        case idle
        /// Asking for the microphone, or getting the model ready.
        case preparing
        case listening
    }

    private(set) var state: State = .idle
    /// Why the last start didn't work.
    private(set) var problem: String?
    /// The phrase being said, as understood so far; `final`: it won't change again.
    @ObservationIgnored var onText: ((_ text: String, _ final: Bool) -> Void)?
    @ObservationIgnored var onEnd: (() -> Void)?
    /// It is about to start: whatever else has the microphone gives it up, and `microphoneFree` waits until it has.
    @ObservationIgnored var onStart: (() -> Void)?
    @ObservationIgnored var microphoneFree: (() async -> Void)?
    /// The microphone is about to open, or has closed.
    @ObservationIgnored var onListening: ((Bool) -> Void)?

    /// The dictation under way, and the last one, which may still be closing the microphone.
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var last: Task<Void, Never>?
    /// Stops listening and keeps what was said.
    @ObservationIgnored private var finish: (() async -> Void)?
    /// The dictation active across any window, so another window's Remote Mic can cancel it and wait for release.
    private static weak var active: OnDeviceDictationEngine?

    static func cancelActive() { active?.cancel() }
    static func waitUntilClosed() async { await active?.microphoneClosed() }

    private struct Problem: Error { var text: String }

    /// Starts listening, or stops and keeps what was said, its last words included.
    func toggle() {
        guard run != nil else { return start() }
        guard let finish else { return cancel() } // not listening yet
        self.finish = nil
        Task { await finish() }
    }

    func start() {
        guard run == nil else { return }
        if let other = Self.active, other !== self { other.cancel() }
        Self.active = self
        onStart?()
        problem = nil
        state = .preparing
        let before = last
        let task = Task { [weak self] in
            await before?.value
            await self?.microphoneFree?()
            do {
                try await self?.listen()
            } catch {
                if !Task.isCancelled {
                    self?.problem = (error as? Problem)?.text ?? "Dictation stopped: \(error.localizedDescription)"
                }
            }
            if !Task.isCancelled { self?.ended() }
        }
        run = task
        last = task
    }

    /// Stops at once: what is still being understood is dropped.
    func cancel() {
        guard let run else { return }
        run.cancel()
        ended()
    }

    /// Waits until a dictation that was stopped has let go of the microphone.
    func microphoneClosed() async { await last?.value }

    private func ended() {
        run = nil
        finish = nil
        state = .idle
        onEnd?()
    }

    private func listen() async throws {
        try Task.checkCancellation()
        guard await AVAudioApplication.requestRecordPermission() else {
            throw Problem(text: "Allow the microphone for Darko in Settings › Privacy & Security, or use a dictation "
                + "keyboard.")
        }
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current),
              let microphone = AVCaptureDevice.default(for: .audio) else {
            throw Problem(text: "This device can’t dictate here. Use the keyboard’s own dictation.")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall()
        try Task.checkCancellation()

        // The Mac's sound goes quiet before the microphone opens, and is back only once it has closed.
        onListening?(true)
        defer { onListening?(false) }
        let input = try await CaptureInputSequenceProvider.providerWithSession(from: microphone,
                                                                               compatibleWith: [transcriber])
        let session = input.captureSession
        session.configuresApplicationAudioSessionToMixWithOthers = true
        let sound = Capture(session: session)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.start(inputSequence: input.analyzerInputs)
            try Task.checkCancellation()
            await sound.setRunning(true)
            try Task.checkCancellation()
            state = .listening
            finish = {
                await sound.setRunning(false)
                try? await analyzer.finalize(through: nil) // the last words, then the results end
                await analyzer.cancelAndFinishNow()
            }
            for try await result in transcriber.results {
                try Task.checkCancellation()
                onText?(String(result.text.characters), result.isFinal)
            }
        } catch {
            await Self.close(sound, analyzer)
            throw error
        }
        await Self.close(sound, analyzer)
    }

    private static func close(_ sound: Capture, _ analyzer: SpeechAnalyzer) async {
        await sound.setRunning(false)
        await analyzer.cancelAndFinishNow()
    }

    /// The capture session off the main thread, where its start and stop may block (each awaited before the next).
    private struct Capture: @unchecked Sendable {
        let session: AVCaptureSession

        @concurrent nonisolated func setRunning(_ on: Bool) async {
            if on { session.startRunning() } else { session.stopRunning() }
        }
    }
}
