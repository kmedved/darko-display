// Darko Host: puts Darko Microphone's driver (Drivers/DarkoMicrophone, carried in this app) where Core Audio loads it
// from, or takes it away. Only when asked, from the status menu; `scripts/darko-mic-driver` does the same from a shell.
//
// Either needs an administrator, and restarts Core Audio, which cuts off every sound and recording on this Mac for a
// moment: whatever is in use is named before the password is asked for.

import AppKit
import DarkoAudioHost
import Foundation
import Security

@MainActor
final class HostMicDriverInstaller {
    enum Status: Equatable {
        case notInstalled, installed
        /// Another build's.
        case outdated
    }

    private nonisolated static let bundleName = "DarkoMicrophone.driver"
    private nonisolated static let installed = "/Library/Audio/Plug-Ins/HAL/" + bundleName
    private static let bundled = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Library/Audio/Plug-Ins/HAL/" + bundleName).path

    var status: Status {
        let binary = "/Contents/MacOS/DarkoMicrophone", files = FileManager.default
        guard files.fileExists(atPath: Self.installed + binary) else { return .notInstalled }
        return files.contentsEqual(atPath: Self.installed + binary, andPath: Self.bundled + binary) ? .installed : .outdated
    }

    /// The administrator's password is being asked for, or Core Audio restarts.
    private(set) var isWorking = false

    func install() {
        guard let team = Self.ownTeam else {
            return tell("Darko Microphone Can’t Be Installed",
                        "This copy of Darko Host isn’t signed, so its driver isn’t either. Use a signed build.")
        }
        let prefix = (Bundle.main.bundleIdentifier ?? "").replacingOccurrences(of: ".host", with: "")
        // Checked where only root can change it any more, then moved into place whole.
        run(title: status == .notInstalled ? "Install Darko Microphone?" : "Reinstall Darko Microphone?", button: "Install",
            text: "This Mac gets a microphone called Darko Microphone, which plays the voice from your iPhone while it is "
                + "the Mac’s mic, and silence otherwise.",
            script: """
                set -e
                staged=$(mktemp -d /Library/Audio/Plug-Ins/.darko.XXXXXX)
                trap 'rm -rf "$staged"' EXIT
                ditto --noqtn \(Self.quoted(Self.bundled)) "$staged/\(Self.bundleName)"
                chown -R root:wheel "$staged"
                chmod -R go-w "$staged"
                codesign --verify --strict -R \(Self.quoted("=anchor apple generic and identifier \"\(prefix).microphone\" "
                    + "and certificate leaf[subject.OU] = \"\(team)\"")) "$staged/\(Self.bundleName)"
                mkdir -p /Library/Audio/Plug-Ins/HAL
                rm -rf \(Self.installed)
                mv "$staged/\(Self.bundleName)" \(Self.installed)
                killall coreaudiod
                """)
    }

    func uninstall() {
        run(title: "Uninstall Darko Microphone?", button: "Uninstall",
            text: "Your iPhone can’t be this Mac’s mic until it is installed again.",
            script: "set -e; rm -rf \(Self.installed); killall coreaudiod")
    }

    /// Asks, naming what a restart of Core Audio cuts off, then runs `script` as an administrator.
    private func run(title: String, button: String, text: String, script: String) {
        guard !isWorking else { return }
        let inUse = DarkoMicDevice.devicesInUse
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text + "\n\nCore Audio restarts, which stops all sound and recording on this Mac for a "
            + "moment."
        if !inUse.isEmpty {
            alert.alertStyle = .critical
            alert.informativeText += "\n\nIn use right now: \(inUse.formatted()). Calls, recordings and playback there "
                + "will be cut off."
        }
        let go = alert.addButton(withTitle: inUse.isEmpty ? button : "\(button) Anyway")
        go.hasDestructiveAction = !inUse.isEmpty
        let cancel = alert.addButton(withTitle: "Cancel")
        if !inUse.isEmpty { // Return is the safe answer then
            go.keyEquivalent = ""
            cancel.keyEquivalent = "\r"
        }
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isWorking = true
        Task {
            let problem = await Self.runAsAdministrator(script)
            isWorking = false
            if let problem { tell("Darko Microphone Wasn’t Changed", problem) }
        }
    }

    /// Nil when it worked, or the person closed the password dialog. (`osascript`, so the Host's main thread never waits
    /// for that dialog.)
    @concurrent private nonisolated static func runAsAdministrator(_ script: String) async -> String? {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "on run argv", "-e",
                             "do shell script (item 1 of argv) with prompt \"Darko Host wants to change this Mac’s audio "
                                 + "drivers.\" with administrator privileges",
                             "-e", "end run", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do { try process.run() } catch { return error.localizedDescription }
        let output = (try? errors.fileHandleForReading.readToEnd()).map { String(decoding: $0, as: UTF8.self) } ?? ""
        process.waitUntilExit()
        // −128: the person cancelled.
        return process.terminationStatus == 0 || output.contains("(-128)") ? nil
            : output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate()
        alert.runModal()
    }

    /// One word of a shell command.
    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The team this process is signed by, if any.
    private static let ownTeam: String? = {
        var code: SecCode?, onDisk: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &onDisk) == errSecSuccess, let onDisk,
              SecCodeCopySigningInformation(onDisk, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()
}
