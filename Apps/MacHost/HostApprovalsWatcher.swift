// Darko Host: what the running Host does for the fleet command line (DEC-05 / DEC-06; HostFleetCLI.swift).
//
// - `HostApprovalsWatcher`: `Darko Host --fleet approvals add|revoke` edits `approved_viewers` (under its
//   `FileStoreLock`) and then raises `approvals.rev`. The running Host watches its data folder for that (a vnode
//   source, and a 500 ms look in case an event is missed; `approved_viewers` changing without a new revision counts
//   too), takes the file's list (`reconcileExternalApprovalsChange`: a revoked viewer's session or handshake ends; a
//   file it can't read confirms nothing and is tried again), waits for the relay to ack the new allowlist (its
//   Worker ends the revoked viewer's relay sessions and TURN credentials before it acks), and writes
//   `approvals.applied`, which the command line waits for. Once at launch too, so a change made while the Host was
//   quit is confirmed.
// - `HostStatusWriter`: `host-status.json`, what `--fleet status` and `diag` report about the running Host (its PID
//   proves it's running), at launch, on every phase, approval or applied change, and every 5 s; removed at Quit.
//
// Every file is JSON, 0600, replaced whole (`FleetFiles.writeJSON`).

import AppKit
import ApplicationServices
import DarkoCore
import Foundation
import GlassActTransport

/// The fleet files in the Host's data folder, and what's in them.
enum HostFleetFiles {
    static let revisionName = "approvals.rev"
    static let appliedName = "approvals.applied"
    static let statusName = "host-status.json"
    static let auditName = "fleet-audit.log"

    static var folder: URL { AppPaths.dataDirectory }
    static var approvedViewersURL: URL { folder.appending(path: IdentityFiles.approvedViewers) }
    static var revisionURL: URL { folder.appending(path: revisionName) }
    static var appliedURL: URL { folder.appending(path: appliedName) }
    static var statusURL: URL { folder.appending(path: statusName) }
    static var auditURL: URL { folder.appending(path: auditName) }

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
    struct Status: Codable, Sendable {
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
        /// The key, abbreviated ("ga1qz8fw3k5… …0d2yhqw4").
        var keyAbbrev: String
        var lastStatusLine: String
        /// The last `approvals.rev` the Host applied.
        var appliedRevision: Int64?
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

    /// The running Host's status: nil when there's none, or its process is gone.
    static func liveStatus() -> Status? {
        guard let status = FleetFiles.readJSON(Status.self, from: statusURL), status.pid != getpid(),
              FleetFiles.isAlive(pid: status.pid) else { return nil }
        return status
    }

    /// This process's own reading of the two permissions (from SSH, macOS may judge the session rather than the app:
    /// prefer the running Host's own reading in `Status.host`).
    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }
}

// MARK: - Approvals

/// Takes `approvals.rev` changes into the running Host and confirms each in `approvals.applied`.
@MainActor
final class HostApprovalsWatcher {
    private weak var controller: HostController?
    private let relay: HostRelay
    private var source: (any DispatchSourceFileSystemObject)?
    private var timer: Timer?
    private var applying = false
    private(set) var appliedRevision: Int64?
    /// `approved_viewers` as last reconciled (modified, size, inode): an edit whose `approvals.rev` never came (the
    /// command line died between the two writes) is taken anyway.
    private var appliedFileStamp: FileStamp?
    /// The last reload failure said (once, not on every retry).
    private var reloadFailure: String?
    /// After each `approvals.applied` (the status writer).
    var onApplied: (() -> Void)?

    init(controller: HostController, relay: HostRelay) {
        self.controller = controller
        self.relay = relay
    }

    /// Main, at launch (after the relay started): reconciles once, then watches.
    func start() {
        let fd = open(HostFleetFiles.folder.path(percentEncoded: false), O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                                   eventMask: [.write, .rename, .delete, .link],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.check() } }
            source.setCancelHandler { close(fd) }
            source.resume()
            self.source = source
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        check(force: true)
    }

    func stop() {
        source?.cancel()
        source = nil
        timer?.invalidate()
        timer = nil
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

    private func check(force: Bool = false) {
        guard !applying else { return } // `apply` looks again when it ends
        let revision = HostFleetFiles.currentRevision()
        let stamp = FileStamp.current(HostFleetFiles.approvedViewersURL)
        guard force || revision != appliedRevision || stamp != appliedFileStamp else { return }
        applying = true
        Task { await apply(revision, stamp: stamp) }
    }

    /// `stamp` is read before the reload, so an edit landing during it differs next time and is taken then.
    private func apply(_ revision: Int64, stamp: FileStamp) async {
        var retryLater = false
        defer {
            applying = false
            if !retryLater { check() } // a failed reload waits for the next tick, not a tight loop
        }
        guard let controller else { return }
        let outcome: (removed: [String], disconnectedSessions: Int)
        do {
            outcome = try controller.reconcileExternalApprovalsChange()
        } catch {
            // Not applied: no `approvals.applied`, and `appliedRevision` stays, so the timer tries again.
            let message = "fleet: approvals not reloaded (retrying): \(error.localizedDescription)"
            if message != reloadFailure { controller.onStatus(message) }
            reloadFailure = message
            retryLater = true
            return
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
    }
}

// MARK: - Status

/// Keeps `host-status.json` current while the Host runs.
@MainActor
final class HostStatusWriter {
    private weak var controller: HostController?
    private let relay: HostRelay
    private let session: @MainActor () -> RedactedDiagnostics.Session
    private let appliedRevision: @MainActor () -> Int64?
    private var timer: Timer?
    private var pending = false
    private var stopped = false

    /// `session`: the Darko session's picture and path, as diagnostics.
    init(controller: HostController, relay: HostRelay, session: @escaping @MainActor () -> RedactedDiagnostics.Session,
         appliedRevision: @escaping @MainActor () -> Int64?) {
        self.controller = controller
        self.relay = relay
        self.session = session
        self.appliedRevision = appliedRevision
    }

    func start() {
        write()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.write() }
        }
    }

    /// Something changed: written on the next main turn (once, however many pokes came).
    func poke() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = false
                self?.write()
            }
        }
    }

    /// Quit: the file goes, so nothing reads a Host that isn't there.
    func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
        try? FileManager.default.removeItem(at: HostFleetFiles.statusURL)
    }

    private func write() {
        guard !stopped, let controller else { return }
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
        let status = HostFleetFiles.Status(
            pid: getpid(), updatedAt: Date(),
            build: RedactedDiagnostics.sanitizedBuild(version: BuildInfo.version, build: BuildInfo.build,
                                                      commit: BuildInfo.commit),
            host: host, session: snapshot.inSession ? session() : .idle,
            relay: .init(state: relay.fleetState, publishedAllowVersion: relayHost?.publishedAllowVersion ?? 0,
                         ackedAllowVersion: relayHost?.ackedAllowVersion ?? 0),
            identityStorage: snapshot.identityStorage,
            keyAbbrev: snapshot.identityFingerprint.isEmpty ? "" : FleetKey.short(snapshot.identityFingerprint),
            lastStatusLine: snapshot.lastStatusLine, appliedRevision: appliedRevision())
        try? FleetFiles.writeJSON(status, to: HostFleetFiles.statusURL)
    }
}

extension HostRelay {
    /// The relay's state in one word, for `host-status.json`.
    var fleetState: String {
        guard Self.deviceSettingOn else { return "off" }
        guard let relay else { return problem == nil ? "notSetUp" : "unavailable" }
        return relay.isOnline ? "online" : "connecting"
    }
}
