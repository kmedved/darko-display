// DarkoEngine — the All Screens overview's snapshots. Derived in approach from Duo Desktop's
// `sendDisplaySnapshots` (app/DuoDesktop at 8249be0; MIT, Copyright (c) 2026 Ben Thompson): one-shot screenshots of
// each display, JPEG, one round at a time. darko-display's own code; no Duo code copied.

#if os(macOS)
import Foundation
public import CoreGraphics
import DarkoCore
import CoreVideo
import ImageIO
import ScreenCaptureKit
import os

/// One display's snapshot, encoded.
struct OverviewCapture: Equatable, Sendable {
    var image: Data
    var width: UInt16
    var height: UInt16
    var format: OverviewImageFormat = .jpeg
    /// The Host's clock (µs) at the capture.
    var capturedAtUS: UInt64
}

/// Where snapshots come from: ScreenCaptureKit (`ScreenCaptureOverviewCapturer`), or a stand-in in tests.
protocol OverviewCapturing: Sendable {
    /// The displays the overview shows, without `excluded` (Glass Act's virtual display, the Aa stage).
    func displayIDs(excluding excluded: Set<UInt32>) async throws -> [UInt32]
    /// One snapshot of `displayID`, its longer side at most `maxSide` pixels, JPEG at `quality` (0…1), without the
    /// windows `excludedWindows` (the Privacy Curtain's black windows: the snapshot shows what is under them).
    func capture(displayID: UInt32, maxSide: Int, quality: Double,
                 excludingWindows excludedWindows: Set<CGWindowID>) async throws -> OverviewCapture
}

enum OverviewCaptureError: Error, Equatable, Sendable {
    case noSuchDisplay(UInt32)
    case encodeFailed
}

/// ScreenCaptureKit one-shot screenshots (`SCScreenshotManager`), which never touch the session's running
/// `SCStream`: BGRA, sRGB, no cursor, even dimensions, encoded as JPEG through `CGImageDestination` (macOS writes
/// neither WebP nor AVIF). The display list is cached for `contentCacheSeconds`; a window to leave out that the cached
/// list doesn't have yet (a curtain window just made) has it read again at once.
final class ScreenCaptureOverviewCapturer: OverviewCapturing, @unchecked Sendable {   // cache under `cache`
    static let contentCacheSeconds: Double = 2

    private struct Cached {
        var content: SCShareableContent
        var at: TimeInterval
    }
    private let cache = OSAllocatedUnfairLock<Cached?>(uncheckedState: nil)

    init() {}

    private func shareable(fresh: Bool = false) async throws -> SCShareableContent {
        let now = ProcessInfo.processInfo.systemUptime
        if !fresh, let cached = cache.withLockUnchecked({ $0 }), now - cached.at < Self.contentCacheSeconds {
            return cached.content
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        cache.withLockUnchecked { $0 = Cached(content: content, at: now) }
        return content
    }

    func displayIDs(excluding excluded: Set<UInt32>) async throws -> [UInt32] {
        try await shareable().displays.map { UInt32($0.displayID) }.filter { !excluded.contains($0) }
    }

    func capture(displayID: UInt32, maxSide: Int, quality: Double,
                        excludingWindows excludedWindows: Set<CGWindowID>) async throws -> OverviewCapture {
        var content = try await shareable()
        if !excludedWindows.isSubset(of: Set(content.windows.map(\.windowID))) {
            content = try await shareable(fresh: true)
        }
        guard let display = content.displays.first(where: { UInt32($0.displayID) == displayID }) else {
            throw OverviewCaptureError.noSuchDisplay(displayID)
        }
        let size = Self.scaledSize(width: display.width, height: display.height, maxSide: maxSide)
        let windows = excludedWindows.isEmpty ? [] : content.windows.filter { excludedWindows.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: windows)
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let capturedAtUS = DispatchTime.now().uptimeNanoseconds / 1000
        guard let jpeg = Self.jpeg(image, quality: quality) else { throw OverviewCaptureError.encodeFailed }
        return OverviewCapture(image: jpeg, width: UInt16(clamping: image.width), height: UInt16(clamping: image.height),
                               capturedAtUS: capturedAtUS)
    }

    /// `width`×`height` scaled to fit `maxSide` (never up), each even and at least 2.
    static func scaledSize(width: Int, height: Int, maxSide: Int) -> (width: Int, height: Int) {
        let longer = max(width, height, 1)
        let scale = min(1, Double(max(maxSide, 2)) / Double(longer))
        func even(_ v: Int) -> Int { max(2, Int((Double(v) * scale).rounded()) & ~1) }
        return (even(width), even(height))
    }

    /// `image` as JPEG at `quality` (0…1).
    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality: min(1, max(0.01, quality))] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

/// The Host's half of All Screens: `OVERVIEW_REQUEST`s in, one snapshot per display out, as `OVERVIEW_STATE` plus
/// the chunks for the bulk stream (`DarkoStreamBulkPacer`).
///
/// One capture round at a time: requests that arrive meanwhile wait, coalesced per display ID (a newer request for
/// the same display replaces the older), and run in turn. A request is refused without capturing anything while the
/// screen is locked (`.locked`) or without Screen Recording (`.noScreenRecording`); a display that is excluded or
/// gone is `.notOffered`; a failed capture is `.failed`, and an image past the chunk bounds `.tooLarge`.
/// `cancel(seq:)` drops pending requests and stops the round in progress after its current capture. Every capture
/// leaves out `excludedWindowIDs()` (read at each one), so the Privacy Curtain's black windows never darken a
/// thumbnail.
@MainActor
public final class OverviewThumbnailer {
    /// What happened to one display of a request: its status and, for `.sending`, its chunks.
    typealias Deliver = @MainActor (_ seq: UInt16, _ displayID: UInt32, _ status: OverviewStatus,
                                           _ chunks: [OverviewThumbChunk]) -> Void

    private struct Pending {
        var request: DarkoOverviewRequest
        var deliver: Deliver
    }

    private let capturer: any OverviewCapturing
    private let screenRecordingAllowed: @MainActor () -> Bool
    /// Pending requests, oldest first, at most one per display ID.
    private var pending: [Pending] = []
    private var running = false
    private var runningSeq: UInt16?
    private var roundCancelled = false
    /// Bumped by `reset()`: a round of an older generation delivers nothing more.
    private var generation: UInt64 = 0

    /// Context the session supplies for each round: the screen locked now, and the displays never to show.
    var isLocked: @MainActor () -> Bool = { false }
    var excludedDisplayIDs: @MainActor () -> Set<UInt32> = { [] }
    /// The windows every snapshot leaves out, read at each capture: the Privacy Curtain's (the Host app's
    /// `HostCurtain` sets it), so All Screens shows the screens as the Viewer's picture does, never black.
    public var excludedWindowIDs: @MainActor () -> Set<CGWindowID> = { [] }

    init(capturer: any OverviewCapturing, screenRecordingAllowed: @escaping @MainActor () -> Bool) {
        self.capturer = capturer
        self.screenRecordingAllowed = screenRecordingAllowed
    }

    /// One `OVERVIEW_REQUEST`. `deliver` gets each display's outcome, in order.
    func request(_ request: DarkoOverviewRequest, deliver: @escaping Deliver) {
        pending.removeAll { $0.request.displayID == request.displayID }
        pending.append(Pending(request: request, deliver: deliver))
        runNextIfIdle()
    }

    /// `OVERVIEW_CANCEL`: drops request `seq` (0: every request), pending or in progress.
    func cancel(seq: UInt16) {
        let all = seq == DarkoOverviewCancel.all
        pending.removeAll { all || $0.request.seq == seq }
        if let runningSeq, all || runningSeq == seq { roundCancelled = true }
    }

    /// The session ended: nothing pending, and the round in progress delivers nothing more.
    func reset() {
        generation &+= 1
        pending.removeAll()
        roundCancelled = true
    }

    private func runNextIfIdle() {
        guard !running, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        running = true
        runningSeq = next.request.seq
        roundCancelled = false
        let generation = generation
        Task { @MainActor [weak self] in
            await self?.run(next, generation: generation)
            guard let self else { return }
            self.running = false
            self.runningSeq = nil
            self.runNextIfIdle()
        }
    }

    private func run(_ job: Pending, generation: UInt64) async {
        let request = job.request
        func deliver(_ displayID: UInt32, _ status: OverviewStatus, _ chunks: [OverviewThumbChunk] = []) {
            guard generation == self.generation, !roundCancelled else { return }
            job.deliver(request.seq, displayID, status, chunks)
        }
        if isLocked() { return deliver(request.displayID, .locked) }
        if !screenRecordingAllowed() { return deliver(request.displayID, .noScreenRecording) }
        let excluded = excludedDisplayIDs()
        let displays: [UInt32]
        if request.displayID == DarkoOverviewRequest.allDisplays {
            guard let all = try? await capturer.displayIDs(excluding: excluded) else {
                return deliver(request.displayID, .failed)
            }
            displays = all
        } else if excluded.contains(request.displayID) {
            return deliver(request.displayID, .notOffered)
        } else {
            displays = [request.displayID]
        }
        for displayID in displays {
            guard generation == self.generation, !roundCancelled else { return }
            // The lock may come down mid-round.
            if isLocked() { return deliver(displayID, .locked) }
            let shot: OverviewCapture
            do {
                shot = try await capturer.capture(displayID: displayID, maxSide: Int(request.maxSide),
                                                  quality: Double(request.quality) / 100,
                                                  excludingWindows: excludedWindowIDs())
            } catch OverviewCaptureError.noSuchDisplay {
                deliver(displayID, .notOffered)
                continue
            } catch {
                deliver(displayID, .failed)
                continue
            }
            guard shot.image.count <= Int(OverviewThumbChunk.maxTotalBytes) else {
                deliver(displayID, .tooLarge)
                continue
            }
            guard let chunks = OverviewThumbChunk.chunks(of: shot.image, seq: request.seq, displayID: displayID,
                                                         width: shot.width, height: shot.height, format: shot.format,
                                                         capturedAtUS: shot.capturedAtUS) else {
                deliver(displayID, .failed)
                continue
            }
            deliver(displayID, .sending, chunks)
        }
    }
}
#endif
