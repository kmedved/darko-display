// The one spelling of a Host key fingerprint every part of darko-display compares and stores: the synced directory
// (`HostRecordV1`), the Mac-password Keychain item's account (`MacPasswordVault`) and the per-Mac local settings.
import Foundation

public enum HostFingerprint {
    /// Trimmed, lower-case hex (`QUICIdentity.fingerprint` is SHA-256 of the P-256 SPKI, 64 hex digits).
    public static func canonical(_ fp: String) -> String {
        fp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
