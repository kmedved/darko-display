// Darko Host: the running Host's half of the fleet command line (HostFleetCLI.swift).
//
// - `HostApprovalsWatcher` takes approvals changed outside the Host and confirms them in `approvals.applied`, which
//   the command line waits for.
// - `host-status.json` is what `--fleet status` and `diag` report about the running Host; its PID proves it's running.
//
// Every file is JSON, 0600, replaced whole (`FleetFiles.writeJSON`).

import AppKit
import ApplicationServices
import DarkoCore
import DarkoRelay
import Foundation
import GlassActTransport

/// The fleet files in the Host's data folder, and what's in them.
enum HostFleetFiles {
    static var folder: URL { AppPaths.dataDirectory }
    static var approvedViewersURL: URL { folder.appending(path: IdentityFiles.approvedViewers) }
    static var revisionURL: URL { folder.appending(path: "approvals.rev") }
    static var appliedURL: URL { folder.appending(path: "approvals.applied") }
    static var statusURL: URL { folder.appending(path: "host-status.json") }

    /// `approvals.rev`: raised after every approvals change made outside the Host.
    struct Revision: Codable, Sendable {
        var revision: Int64
        var changedAt: Date
    }

    /// How the relay took an approvals change.
    enum RelayStatus: String, Codable, Sendable {
        /// The Worker acked the new allowlist: a revoked viewer's relay sessions and TURN credentials are gone.
        case acked
        /// The relay is on but offline, or didn't ack within 2 s; it publishes when it's back.
        case relayPending = "relay_pending"
        /// The relay isn't running on this Mac.
        case off
    }

    /// `approvals.applied`: the running Host took the list as of `revision`.
    struct Applied: Codable, Sendable {
        var revision: Int64
        var appliedAt: Date
        var sessionsClosed: Int
        var removedCount: Int
        var relayStatus: RelayStatus
        var pid: Int32
    }

    /// `host-status.json`.
    struct Status: FleetStatus {
        struct Relay: Codable, Sendable {
            /// "off", "notSetUp", "unavailable", "connecting" or "online".
            var state: String
            var publishedAllowVersion: Int64
            var ackedAllowVersion: Int64
        }

        var pid: Int32
        var updatedAt: Date
        var build: String
        var host: RedactedDiagnostics.Host
        var session: RedactedDiagnostics.Session
        var relay: Relay
        /// Where the key is kept ("key in the Secure Enclave").
        var identityStorage: String
        var lastStatusLine: String
    }

    /// The current `approvals.rev` (0 when none).
    static func currentRevision() -> Int64 {
        FleetFiles.readJSON(Revision.self, from: revisionURL)?.revision ?? 0
    }

    /// Raises `approvals.rev` (under its own lock): above the last one and never below the clock in milliseconds, so
    /// a deleted file never makes a revision the Host has already applied.
    static func bumpRevision() throws -> Int64 {
        try FileStoreLock(store: revisionURL).withLock {
            let next = max(currentRevision() + 1, Int64(Date().timeIntervalSince1970 * 1000))
            try FleetFiles.writeJSON(Revision(revision: next, changedAt: Date()), to: revisionURL)
            return next
        }
    }

    /// This process's own reading of the two permissions (from SSH, macOS may judge the session rather than the app:
    /// prefer the running Host's own reading in `Status.host`).
    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }
}

// MARK: - Approvals

/// Takes changes to `approved_viewers` made outside the running Host and confirms each in `approvals.applied`. At
/// launch too, for a change made while the Host was quit.
@MainActor
final class HostApprovalsWatcher {
    private weak var controller: HostController?
    private let relay: HostRelay
    private var folder: FolderWatcher?
    private var applying = false
    private var retry: Task<Void, Never>?
    private var appliedRevision: Int64?
    /// `approved_viewers` as last reconciled: an edit whose `approvals.rev` never came (the command line died between
    /// the two writes) is taken anyway.
    private var appliedFileStamp: FileStamp?
    /// The last reload failure said (once, not on every retry).
    private var reloadFailure: String?
    /// After each `approvals.applied`.
    var onApplied: (() -> Void)?

    init(controller: HostController, relay: HostRelay) {
        self.controller = controller
        self.relay = relay
    }

    /// Main, at launch, after the relay started: a revocation waits for its ack.
    func start() {
        folder = FolderWatcher(HostFleetFiles.folder) { [weak self] in self?.check() }
        check()
    }

    func stop() {
        folder?.stop()
        folder = nil
        retry?.cancel()
    }

    /// What identifies one version of `approved_viewers` without reading it (nil fields: no file).
    struct FileStamp: Equatable {
        var modified: Date?
        var size: Int?
        var inode: Int?

        static func current(_ url: URL) -> FileStamp {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            return FileStamp(modified: attrs?[.modificationDate] as? Date, size: (attrs?[.size] as? NSNumber)?.intValue,
                             inode: (attrs?[.systemFileNumber] as? NSNumber)?.intValue)
        }
    }

    private func check() {
        guard !applying else { return } // looked at again when it ends
        let revision = HostFleetFiles.currentRevision()
        let stamp = FileStamp.current(HostFleetFiles.approvedViewersURL)
        guard revision != appliedRevision || stamp != appliedFileStamp else { return }
        applying = true
        Task {
            let applied = await apply(revision, stamp: stamp)
            applying = false
            if applied {
                check()
            } else {
                retry?.cancel()
                retry = Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { check() }
                }
            }
        }
    }

    /// False when the list couldn't be read: nothing is confirmed. `stamp` is read before the reload, so an edit
    /// landing during it differs next time and is taken then.
    private func apply(_ revision: Int64, stamp: FileStamp) async -> Bool {
        guard let controller else { return false }
        let outcome: (removed: [String], disconnectedSessions: Int)
        do {
            outcome = try controller.reconcileExternalApprovalsChange()
        } catch {
            let message = "fleet: approvals not reloaded (retrying): \(error.localizedDescription)"
            if message != reloadFailure { controller.onStatus(message) }
            reloadFailure = message
            return false
        }
        reloadFailure = nil
        appliedFileStamp = stamp
        // `approvalsChanged()` tells its observers (the relay's among them) one main-queue turn later.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        let relayStatus: HostFleetFiles.RelayStatus
        if let relayHost = relay.relay {
            let acked = await relayHost.waitForAllowAck(minVersion: relayHost.publishedAllowVersion,
                                                        timeout: .seconds(2))
            relayStatus = acked ? .acked : .relayPending
        } else {
            relayStatus = .off
        }
        let applied = HostFleetFiles.Applied(revision: revision, appliedAt: Date(),
                                             sessionsClosed: outcome.disconnectedSessions,
                                             removedCount: outcome.removed.count, relayStatus: relayStatus,
                                             pid: getpid())
        do {
            try FleetFiles.writeJSON(applied, to: HostFleetFiles.appliedURL)
        } catch {
            controller.onStatus("fleet: approvals.applied not written: \(error.localizedDescription)")
        }
        appliedRevision = revision
        onApplied?()
        return true
    }
}

// MARK: - Status

extension HostFleetFiles.Status {
    /// The running Host now. `session`: the Darko session's picture and path, as diagnostics.
    @MainActor
    init(controller: HostController, relay: HostRelay, session: RedactedDiagnostics.Session) {
        let snapshot = controller.liveSnapshot
        let relayHost = relay.relay
        let target = snapshot.captureTarget
        let capture: RedactedDiagnostics.CaptureKind = if target.windowID != 0 { .window }
            else if target.virtualDisplayID != nil { .virtualDisplay }
            else if target.sharedDisplayID != nil { .display }
            else { .none }
        let host = RedactedDiagnostics.Host(
            listening: snapshot.listening, inSession: snapshot.inSession,
            sessionsSinceLaunch: snapshot.sessionsSinceLaunch, approvedViewerCount: snapshot.approvedViewerCount,
            captureKind: capture, relayOnline: relayHost?.isOnline ?? false,
            relayAllowedCount: relayHost?.allowedViewers.count ?? 0,
            relayLiveSessions: relayHost?.liveSessionCount ?? 0,
            screenRecording: HostFleetFiles.screenRecordingGranted, accessibility: HostFleetFiles.accessibilityGranted)
        self.init(pid: getpid(), updatedAt: Date(), build: BuildInfo.fleetStamp, host: host,
                  session: snapshot.inSession ? session : .idle,
                  relay: .init(state: relay.fleetState, publishedAllowVersion: relayHost?.publishedAllowVersion ?? 0,
                               ackedAllowVersion: relayHost?.ackedAllowVersion ?? 0),
                  identityStorage: snapshot.identityStorage, lastStatusLine: snapshot.lastStatusLine)
    }
}

extension HostRelay {
    /// The relay's state in one word, for `host-status.json`.
    var fleetState: String {
        guard RelayDefaults.isOnForDevice() else { return "off" }
        guard let relay else { return problem == nil ? "notSetUp" : "unavailable" }
        return relay.isOnline ? "online" : "connecting"
    }
}
