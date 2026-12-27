import Foundation
import Testing
import GlassActCore
import DarkoCore
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

// Stopping an agent, opening an app and typing composed text: who may, what a lock or a stale lease refuses, and the
// app list too large for the control stream. In the same serialized suite as the others.
extension DarkoEngineTests {
    /// Peers the Host never lets control a session: a View Only key and an agent.
    private static var restricted: [DarkoPeer] { [DarkoPeer(isViewOnly: true), DarkoPeer(isAgent: true)] }

    // MARK: Agents

    /// The Host's status follows each change with this peer's own `canStop`; a person's pause reaches the Host app,
    /// the Mac locked or not, and its new status is the answer.
    @Test func dec07_agentControl_aPersonStopsTheAgent() async throws {
        let rig = Rig("agentStop")
        let actions = Log<DarkoAgentAction>()
        rig.host.onAgentControl = { [host = rig.host] action in
            actions.append(action)
            DispatchQueue.main.async {
                host.sendAgentStatus(DarkoAgentStatus(flags: action == .pause ? [.active, .paused] : .active,
                                                      label: "claude", reason: action == .pause ? "stopped" : ""))
            }
        }
        rig.host.sendAgentStatus(DarkoAgentStatus(flags: [.active, .allowControl], label: "claude"))
        try await rig.startAndOpen()
        #expect(await rig.until { rig.viewer.agentStatus?.active == true }, "the status follows EXT_HELLO")
        #expect(rig.viewer.agentStatus == DarkoAgentStatus(flags: [.active, .allowControl, .canStop], label: "claude"))

        rig.host.screenLockChanged(true)
        #expect(rig.viewer.sendAgentControl(.pause))
        #expect(await rig.until { rig.viewer.agentStatus?.paused == true })
        #expect(actions.all == [.pause] && rig.viewer.agentStatus?.reason == "stopped")
        #expect(rig.viewer.agentStatus?.canStop == true)
        #expect(rig.viewer.sendAgentControl(.resume))
        #expect(await rig.until { rig.viewer.agentStatus?.paused == false })
        #expect(actions.all == [.pause, .resume])

        rig.end()
        #expect(rig.viewer.agentStatus == nil, "gone with the connection")
    }

    /// A view-only key and an agent see the status without `canStop`; what they send anyway reaches no handler, and the
    /// status comes back as it is. So for a key made View Only mid-session.
    @Test func dec07_agentControl_refusedForViewOnlyAndAgents() async throws {
        for peer in Self.restricted {
            let rig = Rig("agentRefused", peer: peer)
            let asked = Log<DarkoAgentAction>()
            rig.host.onAgentControl = { asked.append($0) }
            rig.host.sendAgentStatus(DarkoAgentStatus(flags: [.active, .canStop], label: "claude"))
            try await rig.startAndOpen()
            #expect(await rig.until { rig.viewer.agentStatus != nil })
            #expect(rig.viewer.agentStatus == DarkoAgentStatus(flags: .active, label: "claude"))
            let sent = rig.toViewer(DarkoAgentStatus.sub)
            #expect(rig.viewer.sendAgentControl(.pause))
            #expect(await rig.until { rig.toViewer(DarkoAgentStatus.sub) == sent + 1 }, "answered")
            #expect(asked.all.isEmpty && rig.viewer.agentStatus?.paused == false)
            rig.end()
        }

        let rig = Rig("agentDemoted")
        let asked = Log<DarkoAgentAction>()
        let viewOnly = Flag(false)
        rig.host.onAgentControl = { asked.append($0) }
        rig.host.isPeerViewOnly = { _ in viewOnly.value }
        rig.host.sendAgentStatus(DarkoAgentStatus(flags: .active))
        try await rig.startAndOpen()
        #expect(await rig.until { rig.viewer.agentStatus?.canStop == true })
        viewOnly.value = true
        #expect(rig.viewer.sendAgentControl(.pause))
        #expect(await rig.until { rig.viewer.agentStatus?.canStop == false })
        #expect(asked.all.isEmpty)
        rig.end()
    }

    // MARK: Apps

    private static func apps(_ count: Int) -> [DarkoAppEntry] {
        (0 ..< count).compactMap { DarkoAppEntry(bundleID: "com.example.application-\($0)", name: "Application \($0)") }
    }

    /// A short list goes inline, a long one whole on the bulk stream; both come as the same callback.
    @Test func dec07_appList_inlineAndBulk() async throws {
        let rig = Rig("appList")
        rig.host.onAppListRequest = { Self.apps(12) }
        try await rig.startAndOpen()
        #expect(rig.viewer.sendAppListRequest(token: 1))
        #expect(await rig.until { rig.appLists.count == 1 })
        #expect(rig.appLists.last == DarkoAppList(token: 1, apps: Self.apps(12)))
        #expect(rig.stream.bulkSent.isEmpty && rig.toViewer(DarkoAppList.sub) == 1)

        rig.host.onAppListRequest = { Self.apps(600) }
        #expect(rig.viewer.sendAppListRequest(token: 2))
        #expect(await rig.until { rig.appLists.count == 2 })
        #expect(rig.appLists.last?.token == 2 && rig.appLists.last?.apps == Self.apps(600))
        #expect(rig.stream.bulkAppLists.count == 1 && rig.toViewer(DarkoAppList.sub) == 1, "not inline")

        rig.host.onAppListRequest = { nil }
        #expect(rig.viewer.sendAppListRequest(token: 3))
        #expect(await rig.until { rig.appLists.count == 3 })
        #expect(rig.appLists.last == DarkoAppList(token: 3, status: .failed))
        rig.end()
    }

    /// A view-only key, an agent, a locked Mac and a Host without the feature: refused before any handler, both the
    /// list and the launch. A list read as the Mac locks says `locked` and names nothing.
    @Test func dec07_apps_refusals() async throws {
        let launch = try #require(DarkoAppLaunch(token: 2, shareWindow: true, bundleID: "com.apple.Notes"))
        func refusals(_ rig: Rig, raw: Bool = false) async -> (DarkoAppListStatus?, DarkoAppLaunchStatus?) {
            var asked = 0
            rig.host.onAppListRequest = { asked += 1; return Self.apps(3) }
            rig.host.onAppLaunch = { launch, _ in
                asked += 1
                return DarkoAppLaunchResult(token: launch.token, status: .ok)
            }
            if raw {
                rig.sendRaw(.appListRequest(DarkoAppListRequest(token: 1)))
                rig.sendRaw(.appLaunch(launch))
            } else {
                #expect(rig.viewer.sendAppListRequest(token: 1) && rig.viewer.sendAppLaunch(launch))
            }
            #expect(await rig.until { rig.appLists.count == 1 && rig.launchResults.count == 1 })
            #expect(asked == 0 && rig.appLists.last?.apps.isEmpty == true)
            #expect(rig.appLists.last?.token == 1 && rig.launchResults.last?.token == 2)
            return (rig.appLists.last?.status, rig.launchResults.last?.status)
        }
        for peer in Self.restricted {
            let rig = Rig("appsRefused", peer: peer)
            try await rig.startAndOpen()
            #expect(await refusals(rig) == (.notAllowed, .notAllowed))
            rig.end()
        }
        var options = Rig.options
        options.features.remove(.appLaunch)
        let without = Rig("appsNotOffered", options: options)
        try await without.startAndOpen()
        #expect(!without.viewer.sendAppListRequest(token: 1) && !without.viewer.sendAppLaunch(launch))
        #expect(await refusals(without, raw: true) == (.notOffered, .notOffered))
        without.end()

        let rig = Rig("appsLocked")
        try await rig.startAndOpen()
        rig.host.screenLockChanged(true)
        #expect(await refusals(rig) == (.locked, .locked))
        rig.host.screenLockChanged(false)
        let gate = Gate()
        rig.host.onAppListRequest = {
            await gate.wait()
            return Self.apps(3)
        }
        #expect(rig.viewer.sendAppListRequest(token: 5))
        #expect(await rig.until { gate.waiters == 1 })
        rig.host.screenLockChanged(true)
        gate.open()
        #expect(await rig.until { rig.appLists.count == 2 })
        #expect(rig.appLists.last == DarkoAppList(token: 5, status: .locked))
        rig.end()
    }

    /// A launch answers with the window it shared. A newer launch cancels the one under way, which answers `busy`; the
    /// lock cancels it too, and its answer names nothing; the session's end cancels it, and nothing is sent.
    @Test func dec07_appLaunch_oneAtATimeAndNeverAcrossALock() async throws {
        let rig = Rig("appLaunch")
        let gates = [UInt16: Gate](uniqueKeysWithValues: (2 ... 6).map { ($0, Gate()) })
        var cancelled: [UInt16] = []
        rig.host.onAppLaunch = { launch, mayShare in
            if let gate = gates[launch.token] { await gate.wait() }
            if Task.isCancelled { cancelled.append(launch.token) }
            if !mayShare() { return DarkoAppLaunchResult(token: launch.token, status: .launchedNoWindow) }
            return DarkoAppLaunchResult(token: 999, status: .ok, windowID: 70, appName: "Notes", windowTitle: "Ideas")
        }
        func launch(_ token: UInt16) throws {
            #expect(rig.viewer.sendAppLaunch(try #require(DarkoAppLaunch(token: token, shareWindow: true,
                                                                         bundleID: "com.apple.Notes"))))
        }
        try await rig.startAndOpen()
        try launch(1)
        #expect(await rig.until { rig.launchResults.count == 1 })
        #expect(rig.launchResults.last == DarkoAppLaunchResult(token: 1, status: .ok, windowID: 70, appName: "Notes",
                                                               windowTitle: "Ideas"))
        try launch(2)
        #expect(await rig.until { gates[2]?.waiters == 1 })
        try launch(3)
        #expect(await rig.until { gates[3]?.waiters == 1 })
        gates[2]?.open()
        #expect(await rig.until { rig.launchResults.count == 2 })
        #expect(rig.launchResults.last == DarkoAppLaunchResult(token: 2, status: .busy) && cancelled == [2])
        gates[3]?.open()
        #expect(await rig.until { rig.launchResults.count == 3 })
        #expect(rig.launchResults.last?.token == 3 && rig.launchResults.last?.status == .ok && cancelled == [2])

        try launch(4)
        #expect(await rig.until { gates[4]?.waiters == 1 })
        rig.host.screenLockChanged(true)
        rig.host.screenLockChanged(false)
        gates[4]?.open()
        #expect(await rig.until { rig.launchResults.count == 4 })
        #expect(rig.launchResults.last == DarkoAppLaunchResult(token: 4, status: .locked) && cancelled == [2, 4])

        try launch(6)
        #expect(await rig.until { gates[6]?.waiters == 1 })
        rig.onQueue { $0.host.onDisplaySelect?(7, false, 0, 0) }
        gates[6]?.open()
        #expect(await rig.until { rig.launchResults.count == 5 })
        #expect(rig.launchResults.last == DarkoAppLaunchResult(token: 6, status: .launchedNoWindow))

        try launch(5)
        #expect(await rig.until { gates[5]?.waiters == 1 })
        rig.host.sessionEnded()
        gates[5]?.open()
        #expect(await rig.until { cancelled == [2, 4, 5] })
        #expect(rig.launchResults.count == 5)
        rig.end()
    }

    // MARK: Composed text

    /// What `onHumanText` was asked to type.
    private struct Typed: Equatable, Sendable {
        var text: String
        var pressReturn: Bool
    }

    @Test func composedTextAndPausePrecedeInputInTheSameRead() async throws {
        let rig = Rig("orderedInput")
        let events = Log<String>()
        rig.host.onHumanText = { _, _ in events.append("composed text"); return true }
        rig.host.onAgentControl = { _ in events.append("pause") }
        rig.onQueue { $0.host.onInput = { _, _, _, _, _ in events.append("input") } }
        try await rig.startAndOpen()
        rig.holdViewerSends()
        #expect(rig.viewer.sendHumanText(try #require(DarkoHumanTextSend(seq: 1, text: "text", pressReturn: false))))
        #expect(rig.send(DarkoInputKind.move, x: 10, y: 20))
        #expect(rig.viewer.sendAgentControl(.pause))
        #expect(rig.send(DarkoInputKind.agentFlag | DarkoInputKind.move, x: 10, y: 20))
        rig.runQueueOnly(ms: 100)
        #expect(events.all.isEmpty)
        rig.releaseViewerSends()
        #expect(await rig.until { events.all.count == 4 })
        #expect(events.all == ["composed text", "input", "pause", "input"])
        rig.end()
    }

    /// A person's text, stamped with a fresh lease, is typed once and answered; an empty Send is Return. Never through
    /// Glass Act's TEXT_INPUT.
    @Test func dec07_humanText_typedForAPersonWithAFreshLease() async throws {
        let rig = Rig("humanText")
        let typed = Log<Typed>(), can = Log<Bool>()
        rig.host.onHumanText = { text, pressReturn in
            typed.append(Typed(text: text, pressReturn: pressReturn))
            return can.all.isEmpty
        }
        let agentText = Log<String>()
        rig.onQueue { $0.host.onTextInput = { agentText.append($0) } }
        try await rig.startAndOpen()
        #expect(rig.viewer.sendHumanText(try #require(DarkoHumanTextSend(seq: 1, text: "Héllo\n👋", pressReturn: false))))
        #expect(rig.viewer.sendHumanText(try #require(DarkoHumanTextSend(seq: 2, text: "", pressReturn: true))))
        #expect(await rig.until { rig.textResults.count == 2 })
        #expect(rig.textResults == [DarkoHumanTextResult(seq: 1, status: .ok), DarkoHumanTextResult(seq: 2, status: .ok)])
        #expect(typed.all == [Typed(text: "Héllo\n👋", pressReturn: false), Typed(text: "", pressReturn: true)])
        #expect(agentText.all.isEmpty)
        #expect(rig.hostLog.all.allSatisfy { !$0.contains("Héllo") } && rig.viewerLog.all.allSatisfy { !$0.contains("Héllo") },
                "never logged")

        // The Host couldn't type it.
        can.append(false)
        #expect(rig.viewer.sendHumanText(try #require(DarkoHumanTextSend(seq: 3, text: "x", pressReturn: false))))
        #expect(await rig.until { rig.textResults.count == 3 })
        #expect([.failed, .noAccessibility].contains(try #require(rig.textResults.last).status))
        rig.end()
    }

    /// Refused, and nothing typed: a view-only key, an agent, a Host without the feature, a locked Mac, a control
    /// character or nothing to type, a missing or stale lease stamp, a password field with the keyboard.
    @Test func dec07_humanText_refusals() async throws {
        let text = try #require(DarkoHumanTextSend(seq: 1, text: "hi", pressReturn: false))
        let typed = Log<Typed>()
        func answer(_ rig: Rig, raw send: DarkoHumanTextSend? = nil) async -> DarkoHumanTextStatus? {
            let before = rig.textResults.count
            if let send { rig.sendRaw(.humanTextSend(send)) } else { #expect(rig.viewer.sendHumanText(text)) }
            #expect(await rig.until { rig.textResults.count == before + 1 })
            return rig.textResults.last?.status
        }
        func rig(_ label: String, options: DarkoHostSession.Options = Rig.options, peer: DarkoPeer = DarkoPeer(),
                 secure: Flag = Flag(false)) async throws -> Rig {
            let rig = Rig(label, options: options, peer: peer, isSecureInput: { secure.value })
            rig.host.onHumanText = { text, pressReturn in
                typed.append(Typed(text: text, pressReturn: pressReturn))
                return true
            }
            try await rig.startAndOpen()
            return rig
        }
        for peer in Self.restricted {
            let r = try await rig("textRefused", peer: peer)
            #expect(await answer(r) == .notAllowed)
            r.end()
        }
        var options = Rig.options
        options.features.remove(.humanText)
        let without = try await rig("textNotOffered", options: options)
        #expect(!without.viewer.sendHumanText(text))
        #expect(await answer(without, raw: text) == .notOffered)
        without.end()

        let secure = Flag(false)
        let r = try await rig("textLease", secure: secure)
        #expect(await answer(r, raw: text) == .late, "no stamp")
        var stale = text
        (stale.leaseGeneration, stale.leaseToken) = (UInt32(try #require(r.host.inputLeaseStatus).generation), 1)
        r.clock.advance(ms: 5_000)
        #expect(await answer(r, raw: stale) == .late, "aged out")
        #expect(!r.viewer.sendHumanText(text), "the Viewer's gate closed with it")
        r.heartbeat()
        r.heartbeat()
        #expect(await r.until { r.isOpen })
        #expect(await answer(r) == .ok && typed.all.count == 1)

        for bad in [("", false), ("a\u{1B}[2J", true)] {
            #expect(await answer(r, raw: DarkoHumanTextSend(seq: 9, text: bad.0, pressReturn: bad.1)) == .invalidText)
        }

        secure.value = true
        #expect(await answer(r) == .secureField)
        secure.value = false
        r.host.screenLockChanged(true)
        #expect(await answer(r) == .locked)
        #expect(typed.all.count == 1, "none of them typed")
        r.end()
    }

    /// A password field taking the Mac's keyboard shows on the Viewer right after `EXT_HELLO` and at each change;
    /// nothing of it is sent, or looked at, without the feature.
    @Test func dec07_secureInput_followsTheMac() async throws {
        let secure = Flag(true)
        let rig = Rig("secureInput", isSecureInput: { secure.value })
        try await rig.startAndOpen()
        #expect(await rig.until { rig.viewer.hostSecureInputActive })
        await rig.idle(0.2)
        #expect(rig.toViewer(DarkoSecureInputState.sub) == 1, "once per change")
        secure.value = false
        #expect(await rig.until { !rig.viewer.hostSecureInputActive })
        secure.value = true
        #expect(await rig.until { rig.viewer.hostSecureInputActive })
        rig.end()
        #expect(!rig.viewer.hostSecureInputActive)

        let looks = Log<Bool>()
        let older = Rig("secureInputOff", viewerFeatures: DarkoFeatures.all.subtracting(.humanText),
                        isSecureInput: { looks.append(true); return true })
        try await older.startAndOpen()
        await older.idle(0.2)
        #expect(looks.all.isEmpty && older.toViewer(DarkoSecureInputState.sub) == 0)
        older.end()
    }
}
