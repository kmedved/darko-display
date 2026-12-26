// darko-display (MIT). Darko Host: the Mac's installed apps for the Viewer's window picker, and opening one of them.
//
// Only an app found here is ever opened, by its own URL through NSWorkspace: a bundle ID from the Viewer is looked up
// in this scan, never run. A launched app's window is shared by Glass Act's own pick (`HostControls.shareWindowByID`),
// so per-window Aa sizes it and puts it back as any other.

import AppKit
import CoreGraphics
import DarkoCore
import Foundation

@MainActor
final class HostAppLauncher {
    /// Where apps are looked for: each folder and the folders in it (`/Applications/Utilities`, a suite's own).
    static let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                          NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    /// How long a launched app has to show a window.
    static let windowWait: Duration = .seconds(3)
    static let windowPoll: Duration = .milliseconds(150)

    private let controls: any HostControls
    private let log: @MainActor (String) -> Void
    /// The last scan: the only apps there are to open, by bundle ID.
    private var installed: [String: URL] = [:]

    init(controls: any HostControls, log: @escaping @MainActor (String) -> Void) {
        self.controls = controls
        self.log = log
    }

    /// The installed apps now (a fresh scan, off the main thread).
    func apps() async -> [DarkoAppEntry] {
        let found = await Self.scan(Self.folders)
        installed = Dictionary(uniqueKeysWithValues: found.map { ($0.entry.bundleID, $0.url) })
        return found.map(\.entry)
    }

    /// One `APP_LAUNCH`, past the session's refusals: opens the app, and with `shareWindow` shares its front window
    /// once it has one. Cancelled (a newer launch, the lock, the session's end), it shares nothing from then on.
    func launch(_ launch: DarkoAppLaunch, stillAllowed: @MainActor () -> Bool,
                mayShare: @MainActor () -> Bool) async -> DarkoAppLaunchResult {
        func answer(_ status: DarkoAppLaunchStatus) -> DarkoAppLaunchResult {
            DarkoAppLaunchResult(token: launch.token, status: status)
        }
        if installed[launch.bundleID] == nil { _ = await apps() }
        guard let url = installed[launch.bundleID] else { return answer(.notFound) }
        guard !Task.isCancelled else { return answer(.busy) }
        guard stillAllowed() else { return answer(.notAllowed) }
        guard !controls.isScreenLocked else { return answer(.locked) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            log("Apps: \(launch.bundleID) didn’t open: \(error.localizedDescription)")
            return answer(.failed)
        }
        log("Apps: opened \(launch.bundleID) for the viewer")
        guard launch.shareWindow else { return answer(.ok) }
        let deadline = ContinuousClock.now + Self.windowWait
        repeat {
            guard !controls.isScreenLocked, stillAllowed(), mayShare() else { break }
            if let window = Self.frontWindow(of: app.processIdentifier),
               await controls.shareWindowByID(window.id, stillAllowed: mayShare) {
                return DarkoAppLaunchResult(token: launch.token, status: .ok, windowID: window.id,
                                            appName: app.localizedName ?? "", windowTitle: window.title)
            }
            try? await Task.sleep(for: Self.windowPoll)
        } while !Task.isCancelled && ContinuousClock.now < deadline
        return answer(.launchedNoWindow)
    }

    /// The app's frontmost real window on screen: layer 0 and no smaller than WINDOW_LIST's least (80 pt a side).
    private static func frontWindow(of pid: pid_t) -> (id: CGWindowID, title: String)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        for info in list as? [[String: Any]] ?? [] {   // front to back
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                      .flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width >= 80, bounds.height >= 80 else { continue }
            return (id, info[kCGWindowName as String] as? String ?? "")
        }
        return nil
    }

    private struct Found: Sendable {
        var entry: DarkoAppEntry
        var url: URL
    }

    /// Every `.app` in `folders`, at most one folder down, each bundle ID once (the first found), but this app.
    @concurrent private nonisolated static func scan(_ folders: [URL]) async -> [Found] {
        var seen: Set<String> = [Bundle.main.bundleIdentifier ?? ""]
        var found: [Found] = []
        for folder in folders {
            guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                            options: [.skipsHiddenFiles, .skipsPackageDescendants])
            else { continue }
            while let url = walk.nextObject() as? URL {
                guard url.pathExtension == "app" else {
                    if walk.level > 1 { walk.skipDescendants() }
                    continue
                }
                guard let bundleID = Bundle(url: url)?.bundleIdentifier, !seen.contains(bundleID),
                      let entry = DarkoAppEntry(bundleID: bundleID, name: name(of: url)) else { continue }
                seen.insert(bundleID)
                found.append(Found(entry: entry, url: url))
            }
        }
        return found
    }

    /// Its name as Finder shows it, without the extension.
    private nonisolated static func name(of url: URL) -> String {
        let shown = FileManager.default.displayName(atPath: url.path)
        return shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
    }
}
