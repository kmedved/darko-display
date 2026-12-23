// darko-display (MIT). Darko Host: small readings of the window server that more than one of its parts needs.

import CoreGraphics
import DarkoHostEngine
import Foundation

extension HostCaptureTarget {
    /// The shared window's app: the Host's own record of the window the Viewer picked, else the window server's.
    var windowOwner: (pid: pid_t, name: String)? {
        guard windowID != 0 else { return nil }
        if let pid = windowOwnerPID { return (pid, windowOwnerName ?? "") }
        return DarkoHostSession.cgWindowOwner(windowID)
    }
}

func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}
