// darko-display (MIT). The saved-Mac directory in the diagnostics for AI (`RedactedDiagnostics.Directory`): counts and
// the sync's state only, never a name, an address or a key. One mapping for the Mac Viewer and the iPhone / iPad app.
import DarkoCore
import Foundation

extension RedactedDiagnostics.Directory {
    /// From the backend in use (nil: the directory couldn't be read). Reads memory only.
    @MainActor
    public init(backend: (any HostDirectoryBackend)?) {
        #if canImport(CloudKit)
        if let cloud = backend as? CloudHostDirectory {
            let metadata = cloud.syncMetadata
            self.init(syncStatus: RedactedDiagnostics.SyncStatus(cloud.status), savedHostCount: metadata.hostCount,
                      unsentCount: metadata.unsentCount, zoneMade: metadata.zoneMade)
            return
        }
        #endif
        self.init(syncStatus: backend == nil ? .off : .local, savedHostCount: backend?.hosts.count ?? 0)
    }

    /// From the file, as the fleet command line reads it without syncing: `syncStatus` is what the caller knows.
    public init(metadata: DirectorySyncMetadata, syncStatus: RedactedDiagnostics.SyncStatus) {
        self.init(syncStatus: syncStatus, savedHostCount: metadata.hostCount, unsentCount: metadata.unsentCount,
                  zoneMade: metadata.zoneMade)
    }

    /// The hints these counts call for.
    public var hints: [RedactedDiagnostics.Hint] {
        var hints: [RedactedDiagnostics.Hint] = []
        switch syncStatus {
        case .signedOut: hints.append(.signInToICloud)
        case .notNow: hints.append(.iCloudPaused)
        case .on, .local, .checking, .off: break
        }
        if unsentCount > 0 { hints.append(.unsentDirectoryChanges) }
        if savedHostCount == 0 { hints.append(.noSavedHosts) }
        return hints
    }
}

#if canImport(CloudKit)
extension RedactedDiagnostics.SyncStatus {
    public init(_ status: CloudHostDirectory.Status) {
        switch status {
        case .off: self = .off
        case .checking: self = .checking
        case .on: self = .on
        case .signedOut: self = .signedOut
        case .notNow: self = .notNow
        }
    }
}
#endif
