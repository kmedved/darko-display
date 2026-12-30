@testable import DarkoCore

/// `DARKO_EXT` bodies: the sub byte, then the payload.
extension DarkoExtMessage {
    var body: [UInt8] { [sub] + encodePayload() }
    static func decode(_ body: [UInt8]) -> DarkoExtMessage? { decode(sub: body[0], payload: body.dropFirst()) }
}

func utf8(_ s: String) -> [UInt8] { Array(s.utf8) }
/// A string as the wire carries it: its length, then its UTF-8.
func str8(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + utf8(s) }
func bytes(_ byte: UInt8, _ count: Int) -> [UInt8] { Array(repeating: byte, count: count) }

/// A made-up word only; no real password appears in any test.
let madeUpWord = utf8("pretend-word-42")

enum WireVectors {
    /// Every message with its exact body.
    static let golden: [(DarkoExtMessage, [UInt8])] = [
        (.extHello(DarkoExtHello()), [0x01, 0x01, 0xFF, 0x5F, 0x01, 0x00, 0x01, 0x01]),
        (.extHello(DarkoExtHello(extVersion: 1, features: [.fidelity, .audio], codecs: [DarkoWire.Codec.aacELD])),
         [0x01, 0x01, 0x03, 0x00, 0x00, 0x00, 0x01, 0x01]),
        (.extHello(DarkoExtHello(extVersion: 1, features: .fidelity, codecs: [])),
         [0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00]),
        (.extHello(DarkoExtHello(extVersion: 2, features: DarkoFeatures(rawValue: 0xFFFF_FFFF), codecs: [1, 2, 3])),
         [0x01, 0x02, 0xFF, 0xFF, 0xFF, 0xFF, 0x03, 0x01, 0x02, 0x03]),
        (.fidelitySet(DarkoFidelitySet(mode: .hybridAuto)), [0x02, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x00]),
        (.fidelitySet(DarkoFidelitySet(mode: .strictLossless)), [0x02, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x00]),
        (.fidelitySet(DarkoFidelitySet(mode: .compressed, params: .default)),
         [0x02, 0x02, 0xAC, 0x0D, 0x00, 0x00, 0xDC, 0x05, 0x00, 0x00, 0x4B, 0x01]),
        (.fidelitySet(DarkoFidelitySet(mode: .compressed, params: CompressedParams(
            maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 75, holdVideo: true))),
         [0x02, 0x02, 0xC4, 0x09, 0x00, 0x00, 0xE8, 0x03, 0x00, 0x00, 0x4B, 0x01]),
        // Explicit 0 (automatic) and 100 (native) travel as they are.
        (.fidelitySet(DarkoFidelitySet(mode: .compressed, params: CompressedParams(captureScalePct: 100))),
         [0x02, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0x64, 0x00]),
        (.fidelityState(FidelityState(mode: .strictLossless, status: .applied, exact: true, captureWidth: 5120,
                                      captureHeight: 2880)),
         [0x03, 0x01, 0x00, 0x01, 0x00, 0x14, 0x40, 0x0B, 0x00]),
        (.fidelityState(FidelityState(mode: .hybridAuto, status: .partial, exact: false, captureWidth: 1920,
                                      captureHeight: 1080, rungHalved: true, videoActive: true)),
         [0x03, 0x00, 0x02, 0x00, 0x80, 0x07, 0x38, 0x04, 0x03]),
        (.fidelityState(FidelityState(mode: .compressed, status: .notNow, exact: false, captureWidth: 1,
                                      captureHeight: 2, videoActive: true)),
         [0x03, 0x02, 0x01, 0x00, 0x01, 0x00, 0x02, 0x00, 0x02]),
        (.audioSet(DarkoAudioSet(enabled: true, source: .wholeMac)), [0x10, 0x01, 0x01]),
        (.audioSet(DarkoAudioSet(enabled: false, source: .followSharedContent)), [0x10, 0x00, 0x00]),
        (.audioState(DarkoAudioState(status: .capturing, source: .app, epoch: 0x0102, label: "Safari")),
         [0x11, 0x02, 0x01, 0x02, 0x01, 0x06, 0x53, 0x61, 0x66, 0x61, 0x72, 0x69, 0x00]),
        (.audioState(DarkoAudioState(status: .failed, source: .desktop, epoch: 7, problem: "No grant")),
         [0x11, 0x03, 0x00, 0x07, 0x00, 0x00] + str8("No grant")),
        (.audioState(DarkoAudioState(status: .locked, source: .test, epoch: 65535, label: "Desktop audio",
                                     problem: "The Mac is locked")),
         [0x11, 0x04, 0x02, 0xFF, 0xFF] + str8("Desktop audio") + str8("The Mac is locked")),

        (.lockState(DarkoLockState(epoch: 0x0102, state: .lockedReady, canUnlock: true, retryAfterSec: 0x0304)),
         [0x20, 0x02, 0x01, 0x02, 0x01, 0x00, 0x04, 0x03]),
        (.lockState(DarkoLockState(epoch: 9, state: .offConsole, canUnlock: false, reason: .offConsole)),
         [0x20, 0x09, 0x00, 0x03, 0x00, 0x06, 0x00, 0x00]),
        (.unlockRequest(DarkoUnlockRequest(requestID: 7, epoch: 0x0102, password: madeUpWord)!),
         [0x21, 0x07, 0x00, 0x02, 0x01, 0x0F, 0x00] + madeUpWord + bytes(0, 241)),
        (.unlockRequest(DarkoUnlockRequest(requestID: 2, epoch: 3, password: bytes(0x7A, 256))!),
         [0x21, 0x02, 0x00, 0x03, 0x00, 0x00, 0x01] + bytes(0x7A, 256)),
        (.unlockResult(DarkoUnlockResult(requestID: 7, epoch: 0x0102, result: .wrongPassword, retryAfterSec: 900)),
         [0x22, 0x07, 0x00, 0x02, 0x01, 0x01, 0x84, 0x03]),
        (.unlockResult(DarkoUnlockResult(requestID: 0xFFFF, epoch: 0, result: .typed)),
         [0x22, 0xFF, 0xFF, 0x00, 0x00, 0x08, 0x00, 0x00]),
        (.overviewRequest(DarkoOverviewRequest(seq: 0x0A0B, displayID: 0x0102_0304, maxSide: 480, quality: 50,
                                               format: .jpeg)),
         [0x30, 0x0B, 0x0A, 0x04, 0x03, 0x02, 0x01, 0xE0, 0x01, 0x32, 0x01]),
        (.overviewRequest(DarkoOverviewRequest(seq: 1, maxSide: 64, quality: 1, format: .heic)),
         [0x30, 0x01, 0x00, 0, 0, 0, 0, 0x40, 0x00, 0x01, 0x02]),
        (.overviewState(DarkoOverviewState(seq: 5, displayID: 2, status: .sending, totalBytes: 40_000)),
         [0x31, 0x05, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x40, 0x9C, 0x00, 0x00]),
        (.overviewCancel(DarkoOverviewCancel(seq: 0x1234)), [0x32, 0x34, 0x12]),
        (.windowAaSet(DarkoWindowAaSet(seq: 1, windowID: 0xABCD, enabled: true, aaX100: 75, paneWidth: 1180,
                                       paneHeight: 820)),
         [0x40, 0x01, 0x00, 0xCD, 0xAB, 0x00, 0x00, 0x01, 0x4B, 0x00, 0x9C, 0x04, 0x34, 0x03]),
        (.windowAaState(DarkoWindowAaState(seq: 1, windowID: 0xABCD, status: .applied, flags: [.minClamped, .staged],
                                           appliedAaX100: 83, actualWidth: 1422, actualHeight: 988)),
         [0x41, 0x01, 0x00, 0xCD, 0xAB, 0x00, 0x00, 0x01, 0x05, 0x53, 0x00, 0x8E, 0x05, 0xDC, 0x03]),
        (.windowAaCaps(DarkoWindowAaCaps(flags: [.accessibility, .stageAvailable], stageDisplayID: 0x10)),
         [0x42, 0x03, 0x10, 0x00, 0x00, 0x00]),

        (.inputLease(DarkoInputLease(generation: 0x0102, token: 0x0304_0506, maxAgeMs: 350, heartbeatMs: 125)),
         [0x50, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x5E, 0x01, 0x7D, 0x00]),
        (.inputLease(DarkoInputLease(generation: 0xFFFF, token: .max, maxAgeMs: 2000, heartbeatMs: 50)),
         [0x50, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xD0, 0x07, 0x32, 0x00]),
        (.inputStamp(DarkoInputStamp(generation: 7, token: 0x0A0B_0C0D)),
         [0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x00]),
        (.inputStamp(DarkoInputStamp(generation: 7, token: 0x0A0B_0C0D, isRelease: true)),
         [0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x01]),
        (.inputResync(DarkoInputResync(generation: 0x0203, token: 0x1122_3344, surfacePresentedSeq: 0x5566_7788)),
         [0x52, 0x03, 0x02, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55]),
        (.inputResyncAck(DarkoInputResyncAck(generation: 0x0203, echoedToken: 0x1122_3344,
                                             surfacePresentedSeq: 0x5566_7788)),
         [0x53, 0x03, 0x02, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55]),
        (.inputLeaseAck(DarkoInputLeaseAck(generation: 0x0102, token: 0x0304_0506)),
         [0x54, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03]),

        (.menuBarRequest(.topLevel(token: 0x0102)), [0x60, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
        (.menuBarRequest(DarkoMenuBarRequest(token: 7, version: 0x0304_0506, path: [3, 0x0102], title: "File")!),
         [0x60, 0x07, 0x00, 0x00, 0x06, 0x05, 0x04, 0x03, 0x02, 0x03, 0x00, 0x02, 0x01] + str8("File")),
        (.menuBarTree(DarkoMenuBarTree(
            token: 0, version: 0x0A0B_0C0D, appPID: 0x1234, status: .ok, flags: .stale, app: "Xcode",
            bundleID: "com.apple.dt.Xcode",
            items: [DarkoMenuBarItem(index: 1, flags: .submenu, title: "File"),
                    DarkoMenuBarItem(index: 2, flags: .submenu, title: "Edit")])!),
         [0x61, 0x00, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x34, 0x12, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]
            + str8("Xcode") + str8("com.apple.dt.Xcode") + [0x00, 0x02, 0x00]
            + [0x01, 0x00, 0x04, 0x00] + str8("File") + [0x00]
            + [0x02, 0x00, 0x04, 0x00] + str8("Edit") + [0x00]),
        (.menuBarTree(DarkoMenuBarTree(
            token: 5, version: 1, appPID: -1, path: [2], more: 3,
            items: [DarkoMenuBarItem(index: 0, mark: "✓", title: "Bold", key: "⌘B"),
                    .separator(index: 1),
                    DarkoMenuBarItem(index: 2, flags: .disabled, title: "Italic", key: "⌘I")])!),
         [0x61, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x00, 0x00, 0x01, 0x02, 0x00,
          0x03, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00]
            + [0x00, 0x00, 0x00, 0x03, 0xE2, 0x9C, 0x93] + str8("Bold") + [0x04, 0xE2, 0x8C, 0x98, 0x42]
            + [0x01, 0x00, 0x01, 0x00, 0x00, 0x00]
            + [0x02, 0x00, 0x02, 0x00] + str8("Italic") + [0x04, 0xE2, 0x8C, 0x98, 0x49]),
        (.menuBarTree(DarkoMenuBarTree(token: 5, version: 3, appPID: 0, status: .notTrusted, note: "Accessibility")!),
         [0x61, 0x05, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00] + str8("Accessibility") + [0x00, 0x00]),
        // The lease stamp trails the title.
        (.menuBarInvoke(DarkoMenuBarInvoke(token: 0x0102, version: 0x0304_0506, appPID: 0x0708, path: [3, 4],
                                           title: "Save")!),
         legacyInvoke + bytes(0, 8)),
        (.menuBarInvoke(DarkoMenuBarInvoke(token: 0x0102, version: 0x0304_0506, appPID: 0x0708, path: [3, 4],
                                           title: "Save", leaseGeneration: 0x0A0B, leaseToken: 0x1122_3344)!),
         legacyInvoke + [0x0B, 0x0A, 0x00, 0x00, 0x44, 0x33, 0x22, 0x11]),
        (.menuBarResult(DarkoMenuBarResult(token: 0x0102, version: 7, outcome: .pressedNoAnswer)),
         [0x63, 0x02, 0x01, 0x07, 0x00, 0x00, 0x00, 0x01, 0x00]),
        (.menuBarResult(DarkoMenuBarResult(token: 4, version: 5, outcome: .notOffered, note: "slow")),
         [0x63, 0x04, 0x00, 0x05, 0x00, 0x00, 0x00, 0x0C] + str8("slow")),

        (.curtainSet(DarkoCurtainSet(seq: 0x0102, enabled: true, hideLocalCursor: false)),
         [0x70, 0x02, 0x01, 0x01, 0x00]),
        (.curtainSet(DarkoCurtainSet(seq: 9, enabled: false)), [0x70, 0x09, 0x00, 0x00, 0x01]),
        (.curtainState(DarkoCurtainState(seq: 0x0102, active: true, status: .virtualDisplay,
                                         flags: [.cursorHidden, .locksOnLift], epoch: 0x0304, screens: 2)),
         [0x71, 0x02, 0x01, 0x01, 0x05, 0x11, 0x04, 0x03, 0x02]),
        (.curtainState(DarkoCurtainState(active: false, status: .takenBack)), [0x71, 0, 0, 0, 6, 0, 0, 0, 0]),

        (.agentStatus(DarkoAgentStatus(flags: [.active, .allowControl, .canStop], label: "claude")),
         [0x80, 0x0D] + str8("claude") + [0x00]),
        (.agentStatus(DarkoAgentStatus(flags: [.active, .paused], label: "claude", reason: "paused from the viewer")),
         [0x80, 0x03] + str8("claude") + str8("paused from the viewer")),
        (.agentControl(DarkoAgentControl(seq: 0x0102, action: .pause)), [0x81, 0x02, 0x01, 0x00]),
        (.agentControl(DarkoAgentControl(seq: 3, action: .resume)), [0x81, 0x03, 0x00, 0x01]),
        (.appListRequest(DarkoAppListRequest(token: 0x0102)), [0x82, 0x02, 0x01]),
        (.appList(DarkoAppList(token: 0x0102, apps: [
            DarkoAppEntry(bundleID: "com.apple.Notes", name: "Notes")!, DarkoAppEntry(bundleID: "a.b", name: "")!])),
         [0x83, 0x02, 0x01, 0x00, 0x02, 0x00] + str8("com.apple.Notes") + str8("Notes") + str8("a.b") + [0x00]),
        (.appList(DarkoAppList(token: 9, status: .locked)), [0x83, 0x09, 0x00, 0x01, 0x00, 0x00]),
        (.appLaunch(DarkoAppLaunch(token: 0x0102, shareWindow: true, bundleID: "com.apple.Notes")!),
         [0x84, 0x02, 0x01, 0x01] + str8("com.apple.Notes")),
        (.appLaunchResult(DarkoAppLaunchResult(token: 0x0102, status: .ok, windowID: 0x0304_0506, appName: "Notes",
                                               windowTitle: "Ideas")),
         [0x85, 0x02, 0x01, 0x00, 0x06, 0x05, 0x04, 0x03] + str8("Notes") + str8("Ideas")),
        (.appLaunchResult(DarkoAppLaunchResult(token: 1, status: .busy)), [0x85, 1, 0, 7, 0, 0, 0, 0, 0, 0]),
        (.humanTextSend(DarkoHumanTextSend(seq: 0x0102, text: "Hé\n", pressReturn: false, leaseGeneration: 0x0A0B,
                                           leaseToken: 0x1122_3344)!),
         [0x86, 0x02, 0x01, 0x00, 0x0B, 0x0A, 0x00, 0x00, 0x44, 0x33, 0x22, 0x11, 0x04, 0x00, 0x48, 0xC3, 0xA9, 0x0A]),
        (.humanTextSend(DarkoHumanTextSend(seq: 5, text: "", pressReturn: true)!),
         [0x86, 0x05, 0x00, 0x01] + bytes(0, 8) + [0x00, 0x00]),
        (.humanTextResult(DarkoHumanTextResult(seq: 0x0102, status: .secureField)), [0x87, 0x02, 0x01, 0x02]),
        (.secureInputState(DarkoSecureInputState(secure: true)), [0x88, 0x01]),
        (.secureInputState(DarkoSecureInputState(secure: false)), [0x88, 0x00]),
        (.fileOffer(DarkoFileOffer(id: 0x0102_0304, size: 0x0102_0304_0506_0708, kind: .image, name: "Screen.png",
                                   leaseGeneration: 0x0A0B, leaseToken: 0xC1C2_C3C4)),
         [0xA0, 4, 3, 2, 1, 8, 7, 6, 5, 4, 3, 2, 1, 1, 0x0B, 0x0A, 0, 0, 0xC4, 0xC3, 0xC2, 0xC1]
            + str8("Screen.png")),
        (.fileState(DarkoFileState(id: 0x0102_0304, status: .saved, received: 0x10002, name: "Screen 2.png")),
         [0xA1, 4, 3, 2, 1, 1, 2, 0, 1, 0, 0, 0, 0, 0] + str8("Screen 2.png")),
        (.fileChunk(DarkoFileChunk(id: 0x0102_0304, offset: 0x0102_0304_0506_0708, bytes: [0xAB, 0xCD])!),
         [0xA2, 4, 3, 2, 1, 8, 7, 6, 5, 4, 3, 2, 1, 2, 0, 0xAB, 0xCD]),
        (.fileCancel(DarkoFileCancel(id: 0x0102_0304)), [0xA3, 4, 3, 2, 1]),
        (.fileAction(DarkoFileAction(seq: 0x0102, id: 0x0304_0506, action: .paste,
                                     leaseGeneration: 0x0A0B, leaseToken: 0xC1C2_C3C4)),
         [0xA4, 2, 1, 6, 5, 4, 3, 2, 0x0B, 0x0A, 0, 0, 0xC4, 0xC3, 0xC2, 0xC1]),
        (.fileActionResult(DarkoFileActionResult(seq: 0x0102, status: .secureField)), [0xA5, 2, 1, 7]),
        (.fileCopiedRequest(DarkoFileCopiedRequest(seq: 0x0102, leaseGeneration: 0x0A0B, leaseToken: 0xC1C2_C3C4)),
         [0xA6, 2, 1, 0x0B, 0x0A, 0, 0, 0xC4, 0xC3, 0xC2, 0xC1]),
        (.fileCopied(DarkoFileCopied(seq: 0x0102, status: .ready, id: 0x0304_0506, size: 0x0102_0304_0506_0708,
                                     kind: .image, name: "Report.pdf")),
         [0xA7, 2, 1, 0, 6, 5, 4, 3, 8, 7, 6, 5, 4, 3, 2, 1, 1] + str8("Report.pdf")),
        (.fileCopied(DarkoFileCopied(seq: 0x0102, status: .several)), [0xA7, 2, 1, 2] + bytes(0, 14)),
        (.fileGet(DarkoFileGet(id: 0x0102_0304, leaseGeneration: 0x0A0B, leaseToken: 0xC1C2_C3C4)),
         [0xA8, 4, 3, 2, 1, 0x0B, 0x0A, 0, 0, 0xC4, 0xC3, 0xC2, 0xC1]),
        (.fileGetState(DarkoFileGetState(id: 0x0102_0304, status: .changed)), [0xA9, 4, 3, 2, 1, 2]),
        (.fileGetAck(DarkoFileGetAck(id: 0x0102_0304, received: 0x10002)),
         [0xAA, 4, 3, 2, 1, 2, 0, 1, 0, 0, 0, 0, 0]),
        (.fileGetCancel(DarkoFileGetCancel(id: 0x0102_0304)), [0xAB, 4, 3, 2, 1]),
    ] + remoteMicGolden

    /// An older Viewer's `MENUBAR_INVOKE`, which ends at the title.
    static let legacyInvoke: [UInt8] = [0x62, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x08, 0x07, 0x00, 0x00, 0x02, 0x03,
                                        0x00, 0x04, 0x00] + str8("Save")

    /// Flag bits this build doesn't know, and what the message reads as without them.
    static let unknownFlags: [([UInt8], DarkoExtMessage)] = [
        ([0x02, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFE], .fidelitySet(DarkoFidelitySet(mode: .hybridAuto))),
        ([0x41, 0, 0, 1, 0, 0, 0, 0x01, 0xF9, 100, 0, 1, 0, 1, 0],
         .windowAaState(DarkoWindowAaState(seq: 0, windowID: 1, status: .applied, flags: [.minClamped, .restorePending],
                                           appliedAaX100: 100, actualWidth: 1, actualHeight: 1))),
        ([0x42, 0xFC, 0, 0, 0, 0], .windowAaCaps(DarkoWindowAaCaps(flags: .stageEnabled))),
        ([0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0xFE],
         .inputStamp(DarkoInputStamp(generation: 7, token: 0x0A0B_0C0D))),
        ([0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0xFF],
         .inputStamp(DarkoInputStamp(generation: 7, token: 0x0A0B_0C0D, isRelease: true))),
        ([0x60, 1, 0, 0xFF, 0, 0, 0, 0, 0, 0], .menuBarRequest(.topLevel(token: 1, flags: .known))),
        ([0x71, 1, 0, 1, 1, 0xFF, 1, 0, 1],
         .curtainState(DarkoCurtainState(seq: 1, active: true, status: .active, flags: .known, epoch: 1, screens: 1))),
        ([0x80, 0xFF, 0, 0], .agentStatus(DarkoAgentStatus(flags: .known))),
        ([0x86, 1, 0, 0xFE, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0x61],
         .humanTextSend(DarkoHumanTextSend(seq: 1, text: "a", pressReturn: false)!)),
        ([0x90, 0xFF, 1, 1, 0, 0, 0, 0, 0], .remoteMicCaps(DarkoRemoteMicCaps(flags: .known, mode: .ask))),
    ]

    private static let unlock = [0x21, 1, 0, 2, 0, 15, 0] + madeUpWord + bytes(0, 241)
    private static func unlock(_ changes: [Int: UInt8]) -> [UInt8] {
        var body = unlock
        for (i, byte) in changes { body[i] = byte }
        return body
    }

    /// Bodies at the edge of a bound, on the side that still reads.
    static let edges: [[UInt8]] = [
        [0x11, 0x02, 0x00, 0x00, 0x00, 64] + bytes(0x61, 64) + [160] + bytes(0x62, 160),
        unlock([8: 0]), // a zero inside the password: typability is a separate check
        [0x30, 1, 0, 0, 0, 0, 0, 0xC0, 0x03, 100, 0x02], // 960, quality 100
        [0x50, 1, 0, 9, 0, 0, 0, 200, 0, 50, 0],
        [0x50, 1, 0, 9, 0, 0, 0, 0xD0, 0x07, 0xE8, 0x03], // 2000, 1000
        [0x60, 1, 0, 0, 1, 0, 0, 0, 1, 2, 0, 255] + bytes(0x61, 255),
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2, 1, 0, 0, 0] + str8("x"), // only path[0] is the Apple menu's
        [0x80, 1, 64] + bytes(0x61, 64) + [160] + bytes(0x62, 160),
        [0x83, 1, 0, 0, 1, 0, 128] + bytes(0x61, 128) + [64] + bytes(0x62, 64),
        [0x84, 1, 0, 0, 128] + bytes(0x61, 128),
        [0x85, 1, 0, 0, 1, 0, 0, 0, 64] + bytes(0x61, 64) + [128] + bytes(0x62, 128),
        [0x86, 1, 0, 1] + bytes(0, 8) + [0x00, 0x10] + bytes(0x61, 4096),
        [0x86, 1, 0, 0] + bytes(0, 8) + [2, 0, 0x07, 0x1B], // control characters read; the Host answers `invalidText`
        [0x86, 1, 0, 0] + bytes(0, 8) + [0, 0], // so does nothing to type
        [0xA0] + bytes(0, 21) + [200] + bytes(0x61, 200),
        [0xA1] + bytes(0, 13) + [120] + bytes(0x61, 120),
        [0xA2] + bytes(0, 12) + [0, 0x40] + bytes(0x61, 16_384),
        [0xA7] + bytes(0, 16) + [200] + bytes(0x61, 200),
    ] + remoteMicEdges

    /// Bodies a decoder refuses for a value (every short body is refused too: `everyShorterBodyIsMalformed`).
    static let malformed: [[UInt8]] = [
        [0x01, 0x01, 0x03, 0, 0, 0, 0x03, 0x01, 0x01], // three codecs promised, two there
        [0x02, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], // mode 3
        [0x03, 0x00, 0x03, 0x00, 0, 0, 0, 0, 0], // status 3
        [0x03, 0x00, 0x00, 0x02, 0, 0, 0, 0, 0], // exact 2
        [0x10, 0x02, 0x00], // enabled 2
        [0x10, 0x01, 0x02], // source 2
        [0x11, 0x05, 0x00, 0, 0, 0, 0], // status 5
        [0x11, 0x00, 0x03, 0, 0, 0, 0], // source 3
        [0x11, 0x02, 0x00, 0, 0, 65] + bytes(0x61, 65) + [0], // label over 64 bytes
        [0x11, 0x02, 0x00, 0, 0, 0, 161] + bytes(0x61, 161), // problem over 160 bytes
        [0x11, 0x02, 0x00, 0, 0, 1, 0x80, 0], // not UTF-8

        [0x20, 0, 0, 4, 1, 0, 0, 0], // state 4
        [0x20, 0, 0, 1, 2, 0, 0, 0], // canUnlock 2
        [0x20, 0, 0, 1, 0, 7, 0, 0], // reason 7
        unlock([5: 0]), // length 0
        unlock([5: 0x01, 6: 0x01]), // length 257
        unlock([5: 0x2C, 6: 0x01]), // length 300
        unlock([7 + 15: 0x01]), // the first padding byte
        unlock([262: 0x20]), // the last padding byte
        unlock([5: 14]), // a length one short leaves a non-zero "padding" byte
        [0x22, 0, 0, 0, 0, 10, 0, 0], // result 10
        [0x30, 1, 0, 0, 0, 0, 0, 63, 0, 1, 2], // side 63
        [0x30, 1, 0, 0, 0, 0, 0, 0xC1, 0x03, 1, 2], // side 961
        [0x30, 1, 0, 0, 0, 0, 0, 64, 0, 0, 2], // quality 0
        [0x30, 1, 0, 0, 0, 0, 0, 64, 0, 101, 2], // quality 101
        [0x30, 1, 0, 0, 0, 0, 0, 64, 0, 1, 0], // format 0
        [0x30, 1, 0, 0, 0, 0, 0, 64, 0, 1, 3], // format 3
        [0x31, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 0], // status 7
        [0x40, 0, 0, 1, 0, 0, 0, 2, 100, 0, 1, 0, 1, 0], // enabled 2
        [0x40, 0, 0, 1, 0, 0, 0, 1, 80, 0, 1, 0, 1, 0], // Aa 80
        [0x40, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0], // Aa 0
        [0x41, 0, 0, 1, 0, 0, 0, 9, 0, 100, 0, 1, 0, 1, 0], // status 9

        [0x50, 1, 0, 9, 0, 0, 0, 199, 0, 125, 0], // age limit 199
        [0x50, 1, 0, 9, 0, 0, 0, 0xD1, 0x07, 125, 0], // age limit 2001
        [0x50, 1, 0, 9, 0, 0, 0, 0, 0, 125, 0], // age limit 0
        [0x50, 1, 0, 9, 0, 0, 0, 0x5E, 0x01, 49, 0], // heartbeat 49
        [0x50, 1, 0, 9, 0, 0, 0, 0x5E, 0x01, 0xE9, 0x03], // heartbeat 1001

        [0x60, 1, 0, 0, 1, 0, 0, 0, 9] + bytes(1, 18) + str8("x"), // nine deep
        [0x60, 1, 0, 0, 1, 0, 0, 0, 1, 0, 0] + str8("x"), // the Apple menu
        [0x60, 1, 0, 0, 1, 0, 0, 0, 1, 2, 0, 0], // a path with no title
        [0x60, 1, 0, 0, 1, 0, 0, 0, 1, 2, 0, 255] + bytes(0x61, 254), // title cut short
        [0x60, 1, 0, 0, 1, 0, 0, 0, 1, 2, 0, 2, 0xC3, 0x28], // not UTF-8
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 1, 0] + str8("x"), // one deep
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0] + str8("x"), // no path
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 1, 0] + str8("x"), // the Apple menu
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 9] + bytes(1, 18) + str8("x"), // nine deep
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2, 1, 0, 0, 0, 0], // no title
        [0x62, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2, 1, 0, 0, 0, 1, 0xFF], // not UTF-8
        [0x63, 1, 0, 1, 0, 0, 0, 13, 0], // outcome 13
        [0x63, 1, 0, 1, 0, 0, 0, 0, 2, 0xE2, 0x9C], // not UTF-8

        [0x70, 1, 0, 2, 0], // enabled 2
        [0x70, 1, 0, 1, 2], // hideLocalCursor 2
        [0x70, 1, 0, 0xFF, 1], // enabled 255
        [0x71, 1, 0, 1, 10, 0, 1, 0, 1], // status 10
        [0x71, 1, 0, 2, 1, 0, 1, 0, 1], // active 2

        [0x80, 1, 65] + bytes(0x61, 65) + [0], // label over 64 bytes
        [0x80, 1, 0, 161] + bytes(0x61, 161), // reason over 160 bytes
        [0x80, 1, 1, 0xFF, 0], // not UTF-8
        [0x81, 1, 0, 2], // action 2
        [0x83, 1, 0, 5, 0, 0], // status 5
        [0x83, 1, 0, 0, 2, 0] + str8("a.b") + str8("App"), // two apps promised, one there
        [0x83, 1, 0, 0, 1, 0, 0] + str8("App"), // no bundle ID
        [0x83, 1, 0, 0, 1, 0, 129] + bytes(0x61, 129) + [0], // bundle ID over 128 bytes
        [0x83, 1, 0, 0, 1, 0] + str8("a.b") + [65] + bytes(0x61, 65), // name over 64 bytes
        [0x84, 1, 0, 2] + str8("a.b"), // shareWindow 2
        [0x84, 1, 0, 1, 0], // no bundle ID
        [0x84, 1, 0, 1, 129] + bytes(0x61, 129), // bundle ID over 128 bytes
        [0x84, 1, 0, 1, 1, 0xFF], // not UTF-8
        [0x85, 1, 0, 8, 0, 0, 0, 0, 0, 0], // status 8
        [0x85, 1, 0, 0, 0, 0, 0, 0, 0, 129] + bytes(0x61, 129), // title over 128 bytes
        [0x86, 1, 0, 0] + bytes(0, 8) + [0x01, 0x10] + bytes(0x61, 4097), // over 4096 bytes
        [0x86, 1, 0, 0] + bytes(0, 8) + [2, 0, 0xC3, 0x28], // not UTF-8
        [0x87, 1, 0, 9], // status 9
        [0x88, 2], // secure 2
        [0xA0] + bytes(0, 21) + [201] + bytes(0x61, 201),
        [0xA1] + bytes(0, 4) + [11] + bytes(0, 9),
        [0xA2] + bytes(0, 14),
        [0xA2] + bytes(0, 12) + [1, 0x40] + bytes(0x61, 16_385),
        [0xA4] + bytes(0, 6) + [3] + bytes(0, 8),
        [0xA5, 0, 0, 9],
        [0xA7, 0, 0, 12] + bytes(0, 14), // status 12
        [0xA7] + bytes(0, 16) + [201] + bytes(0x61, 201),
        [0xA9, 0, 0, 0, 0, 8], // status 8
    ] + remoteMicMalformed
}
