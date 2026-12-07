import Foundation
import Testing
import os
import CoreGraphics
import GlassActWire
import GlassActCore
import GlassActTransport
import DarkoCore
import DarkoAudioHost
import DarkoHostEngine
import DarkoViewerEngine

// M3 in the engine: the menu bar and the Privacy Curtain negotiated (0xFF, and an M2 peer's 0x3F), the menu bar's
// refusals, its inline and bulk trees, late answers dropped, the curtain's gate, echo and pushes, USB and AWDL paths
// for the sound's away, and Picture in Picture's sound. In the same serialized suite as M1 and M2.
extension DarkoEngineTests {
    // MARK: M3.1 Negotiation

    /// Both bits in `.all` (0x1FF): with every bit on both sides the menu bar and the curtain are in force and the
    /// Host's `CURTAIN_STATE` follows its `EXT_HELLO`; with either bit missing on either side, or an M2 peer (0x3F) on
    /// either side, that feature is off: nothing of it is sent, and the Viewer's calls refuse.
    @Test func m3_extHello_menuBarAndCurtainBits() async throws {
        #expect(DarkoFeatures.all.rawValue == 0x1FF)
        #expect(DarkoFeatures.menuBar.rawValue == 0x40 && DarkoFeatures.privacyCurtain.rawValue == 0x80)
        let m2 = DarkoFeatures(rawValue: 0x3F)
        let m3: DarkoFeatures = [.menuBar, .privacyCurtain]
        // (Host offers, Viewer offers)
        var cases: [(host: DarkoFeatures, viewer: DarkoFeatures, label: String)] = [
            (.all, .all, "0xFF both"),
            (.all, m2, "M2 Viewer"),
            (m2, .all, "M2 Host"),
        ]
        for bit in [DarkoFeatures.menuBar, .privacyCurtain] {
            cases.append((DarkoFeatures.all.subtracting(bit), .all, "bit \(bit.rawValue) missing on the Host"))
            cases.append((.all, DarkoFeatures.all.subtracting(bit), "bit \(bit.rawValue) missing on the Viewer"))
        }
        for c in cases {
            var options = M3Rig.options
            options.features = c.host
            let want = c.host.intersection(c.viewer)
            let rig = M3Rig("hello", options: options, viewerFeatures: c.viewer)
            let calls = M3Calls()
            rig.host.onMenuBarRequest = { request in
                calls.requests.append(request)
                return DarkoMenuBarTree.answer(to: request, status: .noMenus)
            }
            rig.host.onFeaturesNegotiated = { features, _ in calls.negotiated.append(features) }
            rig.start()
            let agreed = await waitUntil(rig.pair) {
                rig.viewer.activeFeatures == want && rig.host.activeFeatures == want && !calls.negotiated.isEmpty
            }
            #expect(agreed, "\(c.label)")
            #expect(calls.negotiated == [want], "\(c.label): onFeaturesNegotiated once, with the features in force")
            if c.host == m2 || c.viewer == m2 {
                #expect(want == m2 && want.isDisjoint(with: m3), "\(c.label): an M2 peer keeps both off")
            }
            try await rig.openLease() // a press goes only through an open lease gate
            await rig.idle(0.1)
            let curtain = want.contains(.privacyCurtain)
            #expect(rig.subsToViewer.contains(DarkoWire.Sub.curtainState) == curtain, "\(c.label)")
            #expect((rig.viewer.curtainState != nil) == curtain, "\(c.label)")
            if curtain {
                #expect(rig.viewer.curtainState == DarkoCurtainState(seq: 0, active: false, status: .disabledOnHost),
                        "\(c.label): no curtain handler on this Host")
            }
            let request = DarkoMenuBarRequest.topLevel(token: 1)
            #expect(rig.viewer.sendMenuBarRequest(request) == want.contains(.menuBar), "\(c.label)")
            let invoke = try #require(DarkoMenuBarInvoke(token: 2, version: 1, appPID: 1, path: [1, 1], title: "A"))
            #expect(rig.viewer.sendMenuBarInvoke(invoke) == want.contains(.menuBar), "\(c.label)")
            #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 1, enabled: true)) == curtain, "\(c.label)")
            if want.contains(.menuBar) {
                let asked = await waitUntil(rig.pair) { calls.requests.count == 1 }
                #expect(asked, "\(c.label)")
            } else {
                await rig.idle(0.1)
                #expect(calls.requests.isEmpty && rig.host.counters.menuBarRequestsReceived == 0, "\(c.label)")
            }
            rig.end()
        }
    }

    // MARK: M3.2 Menu bar: not offered

    /// A Host without the menu bar in force, or without a handler, answers `notOffered` itself: a request gets an
    /// empty tree echoing its token, version and path; a press, a result echoing its token and version.
    @Test func m3_menuBar_notOfferedWithoutFeatureOrHandler() async throws {
        for withFeature in [false, true] {
            var options = M3Rig.options
            if !withFeature { options.features.remove(.menuBar) }
            let rig = M3Rig("notOffered", options: options)
            let calls = M3Calls()
            if !withFeature {
                // A handler, but the feature is off: never asked.
                rig.host.onMenuBarRequest = { request in
                    calls.requests.append(request)
                    return DarkoMenuBarTree.answer(to: request, status: .ok)
                }
                rig.host.onMenuBarInvoke = { invoke in
                    calls.invokes.append(invoke)
                    return DarkoMenuBarResult(answering: invoke, outcome: .pressed)
                }
            }
            var trees: [DarkoMenuBarTree] = []
            var results: [DarkoMenuBarResult] = []
            rig.viewer.onMenuBarTree = { trees.append($0) }
            rig.viewer.onMenuBarResult = { results.append($0) }
            try await rig.startAndAgree()
            #expect(rig.viewer.activeFeatures.contains(.menuBar) == withFeature)

            let request = try #require(DarkoMenuBarRequest(token: 41, version: 3, path: [2], title: "Edit"))
            let invoke = try #require(DarkoMenuBarInvoke(token: 42, version: 3, appPID: 7, path: [2, 5],
                                                         title: "Copy"))
            // Without the feature the Viewer refuses to send: the raw sub-ops stand in for a Viewer that sends anyway.
            if withFeature {
                #expect(rig.viewer.sendMenuBarRequest(request))
                #expect(rig.viewer.sendMenuBarInvoke(invoke))
            } else {
                #expect(!rig.viewer.sendMenuBarRequest(request))
                rig.sendRaw(.menuBarRequest(request))
                rig.sendRaw(.menuBarInvoke(invoke))
            }
            let answered = await waitUntil(rig.pair) { trees.count == 1 && results.count == 1 }
            #expect(answered, "withFeature \(withFeature)")
            #expect(trees.first == DarkoMenuBarTree.answer(to: request, status: .notOffered))
            #expect(trees.first?.kind == .menu && trees.first?.items.isEmpty == true)
            #expect(results.first == DarkoMenuBarResult(token: 42, version: 3, outcome: .notOffered))
            #expect(calls.requests.isEmpty && calls.invokes.isEmpty, "never asked")
            #expect(rig.host.counters.menuBarRefusals == 2)
            #expect(rig.host.counters.menuBarRequestsReceived == 1 && rig.host.counters.menuBarInvokesReceived == 1)
            #expect(rig.host.counters.menuBarTreesInline == 1 && rig.host.counters.menuBarResultsSent == 1)
            rig.end()
        }
    }

    // MARK: M3.3 Menu bar: inline and bulk

    /// A small tree rides `DARKO_EXT 0x61`; one over 8 KiB rides the bulk stream whole as TLV `0x20`
    /// (`sendNow`), past the All Screens chunks queued ahead of it, and reaches `onMenuBarTree` while they still go;
    /// the thumbnails still arrive whole after it, and never show the windows the curtain asked to leave out.
    @Test func m3_menuBar_inlineAndBulkPastQueuedThumbnails() async throws {
        let capturer = FakeCapturer(displays: [1, 2], imageBytes: 500_000)
        let rig = M3Rig("routing", capturer: capturer)
        rig.host.thumbnailer.excludedWindowIDs = { [501, 502] }
        let big = M3Menus.bigMenu(token: 0, version: 9, appPID: 4242)
        let small = M3Menus.top(token: 0, version: 9, appPID: 4242)
        #expect(small.encodePayload().count + 1 <= DarkoMenuWire.inlineLimit)
        #expect(big.encodePayload().count + 1 > DarkoMenuWire.inlineLimit)
        #expect(big.items.count == DarkoMenuWire.maxMenuItems && big.more == 100)
        rig.host.onMenuBarRequest = { request in request.isTopLevel ? small : big }
        var trees: [(tree: DarkoMenuBarTree, thumbnailsQueued: Int)] = []
        var thumbs: [OverviewThumbAssembler.Thumbnail] = []
        rig.viewer.onMenuBarTree = { [weak host = rig.host] tree in
            trees.append((tree, host?.bulkPacer?.queuedThumbnails ?? -1))
        }
        rig.viewer.onOverviewThumb = { thumbs.append($0) }
        try await rig.startAndAgree()

        // Small: inline.
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        let top = await waitUntil(rig.pair) { trees.count == 1 }
        #expect(top)
        var expectedTop = small
        expectedTop.token = 1
        #expect(trees.first?.tree == expectedTop, "the request's token on the Host's tree")
        #expect(rig.subsToViewer.filter { $0 == DarkoWire.Sub.menuBarTree }.count == 1)
        #expect(rig.host.counters.menuBarTreesInline == 1 && rig.host.counters.menuBarTreesBulk == 0)
        #expect(rig.viewer.bulkCounters.menuTrees == 0)

        // Thumbnails queued (two of 62 chunks each, 20 ms apart: about 2.5 s), then a big menu.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)))
        let flowing = await waitUntil(rig.pair) { (rig.host.bulkPacer?.counters.chunksSent ?? 0) >= 3 }
        #expect(flowing)
        let request = try #require(DarkoMenuBarRequest(token: 2, version: 9, path: [3], title: "Format"))
        #expect(rig.viewer.sendMenuBarRequest(request))
        let arrived = await waitUntil(rig.pair) { trees.count == 2 }
        #expect(arrived)
        var expectedBig = big
        expectedBig.token = 2
        #expect(trees.last?.tree == expectedBig, "the same tree, whole, from the bulk stream")
        #expect((trees.last?.thumbnailsQueued ?? 0) >= 1, "ahead of the thumbnails still queued")
        #expect(thumbs.isEmpty, "before either thumbnail finished")
        #expect(rig.subsToViewer.filter { $0 == DarkoWire.Sub.menuBarTree }.count == 1, "not inline")
        #expect(rig.host.counters.menuBarTreesBulk == 1)
        #expect(rig.host.bulkPacer?.counters.immediateSent == 1)
        #expect(rig.viewer.bulkCounters.menuTrees == 1 && rig.viewer.bulkCounters.badMenuTrees == 0)
        #expect(rig.stream.sent.allSatisfy { !rig.stream.bulkSent.contains($0) }, "never on the darko stream")

        // The thumbnails go on, whole, around it.
        let both = await waitUntil(rig.pair, timeout: 20) { thumbs.count == 2 }
        #expect(both)
        #expect(thumbs.map(\.image) == [FakeCapturer.image(displayID: 1, bytes: 500_000),
                                        FakeCapturer.image(displayID: 2, bytes: 500_000)])
        #expect(rig.viewer.bulkCounters.malformed == 0 && rig.viewer.bulkCounters.partialsDropped == 0)
        #expect(!capturer.excludedWindowSets.isEmpty && capturer.excludedWindowSets.allSatisfy { $0 == [501, 502] })
        rig.end()
    }

    // MARK: M3.4 Menu bar: late answers

    /// A handler's answer that comes after its connection ended (a reconnect while the menu was read or the item
    /// pressed) is dropped, never sent to the next connection.
    @Test func m3_menuBar_lateAnswerForOldConnectionDropped() async throws {
        let rig = M3Rig("late")
        let gate = M3Gate()
        rig.host.onMenuBarRequest = { request in
            await gate.wait()
            return DarkoMenuBarTree.answer(to: request, status: .ok)
        }
        rig.host.onMenuBarInvoke = { invoke in
            await gate.wait()
            return DarkoMenuBarResult(answering: invoke, outcome: .pressed)
        }
        var trees: [DarkoMenuBarTree] = []
        var results: [DarkoMenuBarResult] = []
        rig.viewer.onMenuBarTree = { trees.append($0) }
        rig.viewer.onMenuBarResult = { results.append($0) }
        try await rig.startAndAgree()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 5)))
        #expect(rig.viewer.sendMenuBarInvoke(try #require(DarkoMenuBarInvoke(token: 6, version: 1, appPID: 9,
                                                                             path: [1, 2], title: "New"))))
        let waiting = await waitUntil(rig.pair) { gate.waiters == 2 }
        #expect(waiting, "both handlers asked")

        // The connection ends and a new one begins while they wait.
        rig.host.sessionEnded()
        let next = TestDarkoStream()
        rig.host.sessionBegan(darkoStream: next, peer: DarkoPeer())
        gate.open()
        let dropped = await waitUntil(rig.pair) { rig.host.counters.menuBarLateAnswersDropped == 2 }
        #expect(dropped)
        await rig.idle(0.1)
        #expect(trees.isEmpty && results.isEmpty)
        #expect(rig.host.counters.menuBarTreesInline == 0 && rig.host.counters.menuBarTreesBulk == 0)
        #expect(rig.host.counters.menuBarResultsSent == 0)
        #expect(next.bulkSent.isEmpty)
        rig.host.sessionEnded()
        rig.viewer.detach()
    }

    // MARK: M3.5 Menu bar: the session's own refusals

    /// Before any handler (so before any accessibility call): a view-only key or an agent gets `notAllowed`, a
    /// locked Mac `locked`, and a press naming a version or app other than the last tree shown `changed`. A press
    /// that passes is the handler's, answered with the invoke's token and version; a pushed top level goes with token
    /// 0 and moves the version a press must name.
    @Test func m3_menuBar_viewOnlyLockedAndStaleRefusals() async throws {
        for peer in [DarkoPeer(isViewOnly: true), DarkoPeer(isAgent: true)] {
            let rig = M3Rig("notAllowed", peer: peer)
            let calls = M3Calls()
            rig.host.onMenuBarRequest = { request in
                calls.requests.append(request)
                return DarkoMenuBarTree.answer(to: request, status: .ok)
            }
            rig.host.onMenuBarInvoke = { invoke in
                calls.invokes.append(invoke)
                return DarkoMenuBarResult(answering: invoke, outcome: .pressed)
            }
            var trees: [DarkoMenuBarTree] = []
            var results: [DarkoMenuBarResult] = []
            rig.viewer.onMenuBarTree = { trees.append($0) }
            rig.viewer.onMenuBarResult = { results.append($0) }
            try await rig.startAndAgree()
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
            #expect(rig.viewer.sendMenuBarInvoke(try #require(DarkoMenuBarInvoke(token: 2, version: 1, appPID: 9,
                                                                                 path: [1, 2], title: "New"))))
            let refused = await waitUntil(rig.pair) { trees.count == 1 && results.count == 1 }
            #expect(refused)
            #expect(trees.first?.status == .notAllowed && trees.first?.token == 1)
            #expect(results.first == DarkoMenuBarResult(token: 2, version: 1, outcome: .notAllowed))
            #expect(!rig.host.pushMenuBarTop(M3Menus.top(token: 0, version: 1, appPID: 9)), "no pushes either")
            #expect(calls.requests.isEmpty && calls.invokes.isEmpty)
            rig.end()
        }

        // Real Host path: `DarkoPeer(transport:)` does not carry Glass Act's per-key View Only approval, which lives
        // in `AgentAccess` and can change mid-session (`isPeerViewOnly` hook).
        do {
            @MainActor final class Flag { var value = true }
            let rig = M3Rig("dynamicViewOnly") // default peer: isViewOnly == false, isAgent == false
            let viewOnly = Flag()
            rig.host.isPeerViewOnly = { _ in viewOnly.value }
            let calls = M3Calls()
            let gate = M3Gate()
            var preCommitOutcome: DarkoMenuOutcome?
            rig.host.onMenuBarRequest = { request in
                calls.requests.append(request)
                return M3Menus.top(token: request.token, version: 3, appPID: 77)
            }
            rig.host.onMenuBarInvoke = { invoke in
                calls.invokes.append(invoke)
                await gate.wait()
                preCommitOutcome = rig.host.canCommitMenuInvoke(invoke)
                return DarkoMenuBarResult(answering: invoke, outcome: preCommitOutcome ?? .pressed)
            }
            var trees: [DarkoMenuBarTree] = []
            var results: [DarkoMenuBarResult] = []
            rig.viewer.onMenuBarTree = { trees.append($0) }
            rig.viewer.onMenuBarResult = { results.append($0) }
            try await rig.startAndAgree()

            // Blocked while View Only is on: 0 handler calls, no pushes.
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
            #expect(rig.viewer.sendMenuBarInvoke(try #require(DarkoMenuBarInvoke(token: 2, version: 3, appPID: 77,
                                                                                 path: [1, 2], title: "New"))))
            #expect(await waitUntil(rig.pair) { trees.count == 1 && results.count == 1 })
            #expect(trees.first?.status == .notAllowed)
            #expect(results.first?.outcome == .notAllowed)
            #expect(!rig.host.pushMenuBarTop(M3Menus.top(token: 0, version: 3, appPID: 77)))
            #expect(calls.requests.isEmpty && calls.invokes.isEmpty)

            // Granted mid-session: top level works, invoke enters handler, then revoked before AXPress -> `notAllowed`.
            viewOnly.value = false
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 3)))
            #expect(await waitUntil(rig.pair) { trees.count == 2 })
            #expect(trees.last?.status == .ok)
            #expect(rig.viewer.sendMenuBarInvoke(try #require(DarkoMenuBarInvoke(token: 4, version: 3, appPID: 77,
                                                                                 path: [1, 2], title: "New"))))
            #expect(await waitUntil(rig.pair) { gate.waiters == 1 })
            viewOnly.value = true
            gate.open()
            #expect(await waitUntil(rig.pair) { results.count == 2 })
            #expect(preCommitOutcome == .notAllowed)
            #expect(results.last?.outcome == .notAllowed)
            rig.end()
        }

        let rig = M3Rig("refusals")
        let calls = M3Calls()
        rig.host.onMenuBarRequest = { request in
            calls.requests.append(request)
            return M3Menus.top(token: 999, version: 7, appPID: 4242)
        }
        rig.host.onMenuBarInvoke = { invoke in
            calls.invokes.append(invoke)
            return DarkoMenuBarResult(token: 999, version: 12_345, outcome: .pressed, note: "ok")
        }
        var trees: [DarkoMenuBarTree] = []
        var results: [DarkoMenuBarResult] = []
        rig.viewer.onMenuBarTree = { trees.append($0) }
        rig.viewer.onMenuBarResult = { results.append($0) }
        try await rig.startAndAgree()

        // Locked: refused without asking.
        rig.host.screenLockChanged(true)
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        #expect(rig.viewer.sendMenuBarInvoke(try #require(DarkoMenuBarInvoke(token: 2, version: 7, appPID: 4242,
                                                                             path: [1, 2], title: "New"))))
        let locked = await waitUntil(rig.pair) { trees.count == 1 && results.count == 1 }
        #expect(locked)
        #expect(trees.last?.status == .locked && trees.last?.token == 1)
        #expect(results.last == DarkoMenuBarResult(token: 2, version: 7, outcome: .locked))
        #expect(calls.requests.isEmpty && calls.invokes.isEmpty)
        rig.host.screenLockChanged(false)

        // The top level shown: version 7 of app 4242, with the request's token whatever the handler said.
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 3)))
        let shown = await waitUntil(rig.pair) { trees.count == 2 }
        #expect(shown)
        #expect(trees.last?.token == 3 && trees.last?.version == 7 && trees.last?.appPID == 4242)

        // Stale version, then another app: changed, without asking.
        func press(_ token: UInt16, version: UInt32, appPID: Int32) async throws -> DarkoMenuBarResult? {
            let before = results.count
            let invoke = try #require(DarkoMenuBarInvoke(token: token, version: version, appPID: appPID,
                                                         path: [1, 2], title: "New"))
            #expect(rig.viewer.sendMenuBarInvoke(invoke))
            let answered = await waitUntil(rig.pair) { results.count == before + 1 }
            #expect(answered)
            return results.last
        }
        #expect(try await press(4, version: 6, appPID: 4242) == DarkoMenuBarResult(token: 4, version: 6,
                                                                                   outcome: .changed))
        #expect(try await press(5, version: 7, appPID: 1) == DarkoMenuBarResult(token: 5, version: 7,
                                                                                outcome: .changed))
        #expect(calls.invokes.isEmpty)

        // The one shown: the handler's, with the invoke's token and version.
        #expect(try await press(6, version: 7, appPID: 4242) == DarkoMenuBarResult(token: 6, version: 7,
                                                                                   outcome: .pressed, note: "ok"))
        #expect(calls.invokes.map(\.token) == [6])

        // A pushed top level (token 0) moves the version: the old one is changed now.
        #expect(rig.host.pushMenuBarTop(M3Menus.top(token: 77, version: 8, appPID: 4242)))
        let pushed = await waitUntil(rig.pair) { trees.count == 3 }
        #expect(pushed)
        #expect(trees.last?.token == 0 && trees.last?.version == 8)
        #expect(!rig.host.pushMenuBarTop(M3Menus.bigMenu(token: 0, version: 8, appPID: 4242)), "only a top level")
        #expect(try await press(7, version: 7, appPID: 4242)?.outcome == .changed)
        #expect(try await press(8, version: 8, appPID: 4242)?.outcome == .pressed)
        #expect(calls.invokes.map(\.token) == [6, 8])
        #expect(rig.host.counters.menuBarRefusals == 5)
        rig.end()
    }

    // MARK: M3.5a Menu bar: the press's lease stamp

    /// With the input lease in force a press is stamped where it is chosen, with the lease the Viewer holds then, and
    /// passes only through an open gate: closed (no lease yet, or "Connection paused"), `sendMenuBarInvoke` is false
    /// at once and nothing goes. The Host checks the stamp at receipt and again right before the press
    /// (`canCommitMenuInvoke`): a press whose lease aged out on the Host's clock while the handler worked, or whose
    /// generation moved (a display switch), is `late` and never made; so is one arriving with a stale or missing stamp.
    @Test func m3_menuBar_invokeLeaseStampedAtSelectionAndRecheckedBeforePress() async throws {
        let rig = M3Rig("invokeLease")
        let calls = M3Calls()
        let press = M3Press()
        rig.host.onMenuBarRequest = { _ in M3Menus.top(token: 0, version: 7, appPID: 4242) }
        rig.host.onMenuBarInvoke = { [weak host = rig.host] invoke in
            calls.invokes.append(invoke)
            if let hold = press.hold { await hold.wait() }
            // Right before AXPress.
            let verdict: DarkoMenuOutcome? = if let host { host.canCommitMenuInvoke(invoke) } else { .late }
            press.verdicts.append(verdict)
            if verdict == nil { press.pressed.append(invoke.token) }
            return DarkoMenuBarResult(answering: invoke, outcome: verdict ?? .pressed)
        }
        var results: [DarkoMenuBarResult] = []
        rig.viewer.onMenuBarResult = { results.append($0) }
        func choose(_ token: UInt16, version: UInt32 = 7) throws -> DarkoMenuBarInvoke {
            try #require(DarkoMenuBarInvoke(token: token, version: version, appPID: 4242, path: [1, 2], title: "New"))
        }

        // Agreed, but the gate isn't open yet (one lease, no checkpoint): the press is refused here, unsent.
        rig.start()
        let agreed = await waitUntil(rig.pair) {
            rig.viewer.activeFeatures.contains(.inputLease) && rig.viewer.activeFeatures.contains(.menuBar)
                && rig.host.viewerHello != nil && rig.viewer.inputLeaseCounters.leasesReceived >= 1
        }
        try #require(agreed)
        #expect(!rig.viewer.inputLeaseOpen)
        #expect(!rig.viewer.sendMenuBarInvoke(try choose(1)), "closed gate: refused at once")
        #expect(rig.viewer.inputLeaseCounters.menuInvokesRefused == 1)
        try await rig.openLease()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 2)))
        let shown = await waitUntil(rig.pair) { rig.host.counters.menuBarTreesInline == 1 }
        #expect(shown)
        #expect(rig.host.counters.menuBarInvokesReceived == 0, "the refused press never reached the Host")

        // Open: stamped with the Viewer's lease now, and made.
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(rig.viewer.sendMenuBarInvoke(try choose(3)))
        let pressed = await waitUntil(rig.pair) { results.count == 1 }
        #expect(pressed)
        #expect(results.last == DarkoMenuBarResult(token: 3, version: 7, outcome: .pressed))
        let first = try #require(calls.invokes.first)
        #expect(first.isLeaseStamped && first.leaseGeneration == UInt32(status.generation) && first.leaseToken != 0)
        #expect(rig.viewer.inputLeaseCounters.menuInvokesStamped == 1 && press.pressed == [3])
        #expect(rig.host.canCommitMenuInvoke(first) == .late, "answered: no longer in flight")

        // The handler is slow and the lease ages out on the Host's clock meanwhile: late, never pressed.
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarInvoke(try choose(4)))
        let waiting = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(waiting)
        let inFlight = try #require(calls.invokes.last)
        #expect(rig.host.canCommitMenuInvoke(inFlight) == nil, "fresh while in flight")
        rig.clock.advance(ms: 1_000)
        press.hold?.open()
        let late = await waitUntil(rig.pair) { results.count == 2 }
        #expect(late)
        #expect(results.last == DarkoMenuBarResult(token: 4, version: 7, outcome: .late))
        #expect(press.pressed == [3] && rig.host.counters.menuBarInvokesStale == 1)

        // The Viewer's own lease aged out too: "Connection paused", and a press is refused unsent.
        #expect(!rig.viewer.sendMenuBarInvoke(try choose(5)))
        #expect(rig.viewer.inputLeasePaused && rig.viewer.inputLeaseCounters.menuInvokesRefused == 2)

        // A Viewer that sends anyway: a stale stamp, or none, is late at receipt, before the handler.
        let invokesBefore = calls.invokes.count
        var stale = try choose(6)
        stale.leaseGeneration = first.leaseGeneration
        stale.leaseToken = first.leaseToken
        rig.sendRaw(.menuBarInvoke(stale))
        rig.sendRaw(.menuBarInvoke(try choose(7)))
        let refused = await waitUntil(rig.pair) { results.count == 4 }
        #expect(refused)
        #expect(results.suffix(2).map(\.outcome) == [.late, .late] && results.suffix(2).map(\.token) == [6, 7])
        #expect(calls.invokes.count == invokesBefore, "never asked")
        #expect(rig.host.counters.menuBarInvokesStale == 3)

        // The link is back: fresh leases and the checkpoint reopen the gate, and a press is made again.
        for _ in 0 ..< 4 where !rig.viewer.inputLeaseOpen {
            rig.heartbeat()
            _ = await waitUntil(rig.pair, timeout: 0.3) { rig.viewer.inputLeaseOpen }
        }
        let reopened = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.inputLeaseStatus?.awaitingResync == false
        }
        try #require(reopened)
        press.hold = nil
        #expect(rig.viewer.sendMenuBarInvoke(try choose(8)))
        let again = await waitUntil(rig.pair) { results.count == 5 }
        #expect(again && results.last?.outcome == .pressed && press.pressed == [3, 8])

        // A display switch while the handler works: the generation moves, the press is late.
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarInvoke(try choose(9)))
        let held = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(held)
        let generation = rig.host.inputLeaseStatus?.generation ?? 0
        rig.host.invalidateInputGeneration(reason: .displaySwitch)
        let moved = await waitUntil(rig.pair) { (rig.host.inputLeaseStatus?.generation ?? 0) == generation &+ 1 }
        #expect(moved)
        press.hold?.open()
        let switched = await waitUntil(rig.pair) { results.count == 6 }
        #expect(switched && results.last == DarkoMenuBarResult(token: 9, version: 7, outcome: .late))
        #expect(press.pressed == [3, 8] && rig.host.counters.menuBarInvokesStale == 4)
        rig.end()
    }

    // MARK: M3.5c Menu bar: the Host's own walk

    /// The Host's own walk to the item ages nothing on a live link: a press the handler holds for 650 ms while the
    /// heartbeats and their echoes keep coming (its stamp now past the 600 ms admission limit) is still made. A
    /// blackout of the same length (no echoes) makes it `late`, and the Mac locking during the walk `locked`.
    @Test func m3_menuBar_slowWalkOnALiveLinkStillPresses() async throws {
        let rig = M3Rig("slowWalk")
        let press = M3Press()
        rig.host.onMenuBarRequest = { _ in M3Menus.top(token: 0, version: 7, appPID: 4242) }
        rig.host.onMenuBarInvoke = { [weak host = rig.host] invoke in
            if let hold = press.hold { await hold.wait() }
            // Right before AXPress.
            let verdict: DarkoMenuOutcome? = if let host { host.canCommitMenuInvoke(invoke) } else { .late }
            press.verdicts.append(verdict)
            if verdict == nil { press.pressed.append(invoke.token) }
            return DarkoMenuBarResult(answering: invoke, outcome: verdict ?? .pressed)
        }
        var results: [DarkoMenuBarResult] = []
        rig.viewer.onMenuBarResult = { results.append($0) }
        func choose(_ token: UInt16) throws -> DarkoMenuBarInvoke {
            try #require(DarkoMenuBarInvoke(token: token, version: 7, appPID: 4242, path: [1, 2], title: "New"))
        }
        /// 650 ms of the handler's walk: with `live`, a heartbeat every 130 ms, each echoed back to the Host.
        func walk(live: Bool) async {
            for _ in 0 ..< 5 {
                rig.clock.advance(ms: 130)
                guard live else { continue }
                let acks = rig.host.counters.inputLeaseAcksValid
                rig.heartbeat()
                let echoed = await waitUntil(rig.pair) { rig.host.counters.inputLeaseAcksValid > acks }
                #expect(echoed)
            }
        }
        try await rig.startAndAgree()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        let shown = await waitUntil(rig.pair) { rig.host.counters.menuBarTreesInline == 1 }
        #expect(shown)
        #expect(rig.host.inputLeaseStatus?.admissionLimitMs == 600)

        // A live link: made.
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarInvoke(try choose(2)))
        let walking = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(walking)
        await walk(live: true)
        press.hold?.open()
        let made = await waitUntil(rig.pair) { results.count == 1 }
        #expect(made && results.last == DarkoMenuBarResult(token: 2, version: 7, outcome: .pressed))
        #expect(press.pressed == [2] && rig.host.counters.menuBarInvokesStale == 0)

        // A blackout during the walk: late, never pressed.
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarInvoke(try choose(3)))
        let walkingDark = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(walkingDark)
        await walk(live: false)
        press.hold?.open()
        let late = await waitUntil(rig.pair) { results.count == 2 }
        #expect(late && results.last == DarkoMenuBarResult(token: 3, version: 7, outcome: .late))
        #expect(press.pressed == [2] && rig.host.counters.menuBarInvokesStale == 1)
        let paused = await waitUntil(rig.pair) { rig.viewer.inputLeasePaused }
        #expect(paused, "the Viewer's own lease aged out too")

        // The link is back; the Mac locks during a live walk: locked, never pressed.
        for _ in 0 ..< 4 where !rig.viewer.inputLeaseOpen {
            rig.heartbeat()
            _ = await waitUntil(rig.pair, timeout: 0.3) { rig.viewer.inputLeaseOpen }
        }
        let reopened = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.inputLeaseStatus?.awaitingResync == false
        }
        try #require(reopened)
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarInvoke(try choose(4)))
        let walkingLocked = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(walkingLocked)
        await walk(live: true)
        rig.host.screenLockChanged(true)
        press.hold?.open()
        let locked = await waitUntil(rig.pair) { results.count == 3 }
        #expect(locked && results.last == DarkoMenuBarResult(token: 4, version: 7, outcome: .locked))
        #expect(press.verdicts.last == .locked && press.pressed == [2])
        rig.end()
    }

    // MARK: M3.6 All Screens and a window's Aa: who may

    /// All Screens and a window's Aa are for a Viewer that may see and change the Mac: a view-only key or an agent
    /// (by its certificate or the Host's own verdict, `isPeerViewOnly`) gets `failed` snapshots and a `refused` Aa,
    /// with nothing captured and the resizer never asked; a session sharing one window gets `failed` snapshots until
    /// it shares a display again.
    @Test func m3_overviewAndWindowAa_refusedForViewOnlyAgentAndSingleWindow() async throws {
        let peers: [(label: String, peer: DarkoPeer, hostSaysViewOnly: Bool)] = [
            ("viewOnly", DarkoPeer(isViewOnly: true), false),
            ("agent", DarkoPeer(isAgent: true), false),
            ("hostViewOnly", DarkoPeer(), true),
        ]
        for (label, peer, hostSaysViewOnly) in peers {
            let capturer = FakeCapturer(displays: [1, 2], imageBytes: 1_000)
            let rig = M3Rig(label, peer: peer, capturer: capturer)
            if hostSaysViewOnly { rig.host.isPeerViewOnly = { _ in true } }
            rig.host.captureTargetChanged(windowID: 42, sharedDisplayID: 1, virtualDisplayID: nil)
            var resizerAsked = 0
            rig.host.onWindowAaSet = { set in
                resizerAsked += 1
                return DarkoWindowAaState(seq: 0, windowID: set.windowID, status: .applied, appliedAaX100: 100,
                                          actualWidth: 1000, actualHeight: 700)
            }
            var states: [DarkoOverviewState] = []
            var aaStates: [DarkoWindowAaState] = []
            rig.viewer.onOverviewState = { states.append($0) }
            rig.viewer.onWindowAaState = { aaStates.append($0) }
            try await rig.startAndAgree()
            #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)))
            #expect(rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 2, windowID: 42, enabled: true, aaX100: 150,
                                                            paneWidth: 1000, paneHeight: 700)))
            let answered = await waitUntil(rig.pair) { !states.isEmpty && !aaStates.isEmpty }
            #expect(answered, "\(label)")
            #expect(states == [DarkoOverviewState(seq: 1, displayID: 0, status: .failed)], "\(label)")
            #expect(aaStates.map(\.status) == [.refused] && aaStates.first?.seq == 2 && resizerAsked == 0, "\(label)")
            #expect(capturer.captureCount == 0 && rig.host.counters.overviewRequestsRefused == 1, "\(label)")
            rig.end()
        }

        // A session sharing one window: no snapshots of every screen; sharing a display again, they go.
        let capturer = FakeCapturer(displays: [1, 2], imageBytes: 1_000)
        let rig = M3Rig("singleWindow", capturer: capturer)
        rig.host.captureTargetChanged(windowID: 42, sharedDisplayID: 1, virtualDisplayID: nil)
        var states: [DarkoOverviewState] = []
        var thumbs: [OverviewThumbAssembler.Thumbnail] = []
        rig.viewer.onOverviewState = { states.append($0) }
        rig.viewer.onOverviewThumb = { thumbs.append($0) }
        try await rig.startAndAgree()
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 3)))
        let refused = await waitUntil(rig.pair) { !states.isEmpty }
        #expect(refused && states == [DarkoOverviewState(seq: 3, displayID: 0, status: .failed)])
        #expect(capturer.captureCount == 0)
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 1, virtualDisplayID: nil)
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 4)))
        let sent = await waitUntil(rig.pair) { thumbs.count == 2 }
        #expect(sent && thumbs.allSatisfy { $0.seq == 4 } && capturer.captureCount > 0)
        rig.end()
    }

    // MARK: M3.5b Menu bar: lock and replacement

    /// A lock while a handler works: its tree never goes (inline or bulk), only a status-only `locked` answer; the
    /// press handler's pre-press check says `locked`, so nothing is pressed. After the unlock a press against a tree
    /// shown before the lock is `changed` until a new tree is shown. A lock and unlock while a handler works still
    /// keep its tree back (`changed`). A tree already on its way to the engine queue when the Mac locks is dropped
    /// there, before its write. A replaced connection's handlers answer nothing, and their presses are `late`.
    @Test func m3_menuBar_lockOrReplacementSuppressesPendingTreesAndPresses() async throws {
        let rig = M3Rig("menuLock")
        let press = M3Press()
        rig.host.onMenuBarRequest = { request in
            if let hold = press.hold { await hold.wait() }
            return request.isTopLevel ? M3Menus.top(token: 0, version: 7, appPID: 4242)
                                      : M3Menus.bigMenu(token: 0, version: 7, appPID: 4242)
        }
        let calls = M3Calls()
        rig.host.onMenuBarInvoke = { [weak host = rig.host] invoke in
            calls.invokes.append(invoke)
            if let hold = press.hold { await hold.wait() }
            let verdict: DarkoMenuOutcome? = if let host { host.canCommitMenuInvoke(invoke) } else { .late }
            press.verdicts.append(verdict)
            if verdict == nil { press.pressed.append(invoke.token) }
            return DarkoMenuBarResult(answering: invoke, outcome: verdict ?? .pressed, note: "Undo Typing")
        }
        var trees: [DarkoMenuBarTree] = []
        var results: [DarkoMenuBarResult] = []
        rig.viewer.onMenuBarTree = { trees.append($0) }
        rig.viewer.onMenuBarResult = { results.append($0) }
        func choose(_ token: UInt16) throws -> DarkoMenuBarInvoke {
            try #require(DarkoMenuBarInvoke(token: token, version: 7, appPID: 4242, path: [1, 2], title: "New"))
        }
        try await rig.startAndAgree()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        let shown = await waitUntil(rig.pair) { trees.count == 1 }
        #expect(shown && trees.last?.status == .ok && trees.last?.items.count == 3)

        // Held: the top level (inline), a 23 KiB menu (bulk) and a press, then the Mac locks.
        press.hold = M3Gate()
        let big = try #require(DarkoMenuBarRequest(token: 11, version: 7, path: [3], title: "Format"))
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 10)))
        #expect(rig.viewer.sendMenuBarRequest(big))
        #expect(rig.viewer.sendMenuBarInvoke(try choose(12)))
        let waiting = await waitUntil(rig.pair) { press.hold?.waiters == 3 }
        #expect(waiting)
        let inFlight = try #require(calls.invokes.last)
        #expect(rig.host.canCommitMenuInvoke(inFlight) == nil)
        rig.host.screenLockChanged(true)
        #expect(rig.host.canCommitMenuInvoke(inFlight) == .locked)
        press.hold?.open()
        let answered = await waitUntil(rig.pair) { trees.count == 3 && results.count == 1 }
        #expect(answered)
        await rig.idle(0.2)
        #expect(trees.dropFirst().map(\.token).sorted() == [10, 11])
        #expect(trees.dropFirst().allSatisfy { $0.status == .locked && $0.items.isEmpty && $0.app.isEmpty })
        #expect(results.last == DarkoMenuBarResult(token: 12, version: 7, outcome: .locked), "no note")
        #expect(press.pressed.isEmpty && press.verdicts == [.locked])
        #expect(rig.host.counters.menuBarAnswersSuperseded == 3)
        #expect(rig.host.counters.menuBarTreesBulk == 0 && rig.stream.bulkSent.isEmpty)
        #expect(rig.viewer.bulkCounters.menuTrees == 0)

        // Unlocked: the tree shown before the lock no longer counts.
        rig.host.screenLockChanged(false)
        press.hold = nil
        #expect(rig.viewer.sendMenuBarInvoke(try choose(13)))
        let stale = await waitUntil(rig.pair) { results.count == 2 }
        #expect(stale && results.last == DarkoMenuBarResult(token: 13, version: 7, outcome: .changed))
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 14)))
        let reshown = await waitUntil(rig.pair) { trees.count == 4 }
        #expect(reshown && trees.last?.status == .ok && trees.last?.token == 14)
        #expect(rig.viewer.sendMenuBarInvoke(try choose(15)))
        let made = await waitUntil(rig.pair) { results.count == 3 }
        #expect(made && results.last == DarkoMenuBarResult(token: 15, version: 7, outcome: .pressed,
                                                           note: "Undo Typing"))
        #expect(press.pressed == [15])

        // Locked and unlocked again while a handler works: still never its tree.
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 16)))
        let held = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(held)
        rig.host.screenLockChanged(true)
        rig.host.screenLockChanged(false)
        press.hold?.open()
        let changed = await waitUntil(rig.pair) { trees.count == 5 }
        #expect(changed && trees.last?.token == 16 && trees.last?.status == .changed && trees.last?.items.isEmpty == true)
        #expect(rig.host.counters.menuBarAnswersSuperseded == 4)

        // A tree on its way to the engine queue when the Mac locks: dropped before its write.
        press.hold = nil
        let inlineBefore = rig.host.counters.menuBarTreesInline
        rig.queue.suspend()
        #expect(rig.host.pushMenuBarTop(M3Menus.top(token: 0, version: 8, appPID: 4242)))
        rig.host.screenLockChanged(true)
        rig.queue.resume()
        let suppressed = await waitUntil(rig.pair) { rig.host.counters.menuBarTreesSuppressed == 1 }
        #expect(suppressed)
        await rig.idle(0.1)
        #expect(rig.host.counters.menuBarTreesInline == inlineBefore && trees.count == 5, "never written")
        rig.host.screenLockChanged(false)

        // Replaced while a press is in flight: its pre-press check is late, and nothing answers on the new one.
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 17)))
        let reshown2 = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(reshown2)
        press.hold?.open()
        let top = await waitUntil(rig.pair) { trees.count == 6 }
        #expect(top && trees.last?.status == .ok)
        press.hold = M3Gate()
        #expect(rig.viewer.sendMenuBarInvoke(try choose(18)))
        let pending = await waitUntil(rig.pair) { press.hold?.waiters == 1 }
        #expect(pending)
        let replaced = try #require(calls.invokes.last)
        rig.host.sessionEnded()
        let next = TestDarkoStream()
        rig.host.sessionBegan(darkoStream: next, peer: DarkoPeer())
        #expect(rig.host.canCommitMenuInvoke(replaced) == .late)
        press.hold?.open()
        let dropped = await waitUntil(rig.pair) { rig.host.counters.menuBarLateAnswersDropped == 1 }
        #expect(dropped && press.verdicts.last == .late && press.pressed == [15])
        #expect(next.bulkSent.isEmpty)
        rig.host.sessionEnded()
        rig.viewer.detach()
    }

    // MARK: M3.5c The bulk pacer's own queue

    /// A menu tree on the bulk stream is written on the pacer's own serial queue, never the engine's (the input
    /// queue), and `sendNow`'s `unless`, asked there right before the write, drops it unsent.
    @Test func m3_bulkPacer_sendNowOnItsOwnQueueAndUnless() async throws {
        let labels = OSAllocatedUnfairLock<[String]>(initialState: [])
        let engineQueue = DispatchQueue(label: "test.engine.m3.inputQueue")
        let pacer = DarkoStreamBulkPacer(send: { _ in
            labels.withLock { $0.append(String(cString: __dispatch_queue_get_label(nil))) }
        })
        let tlv = try #require(M3Menus.bigMenu(token: 1, version: 1, appPID: 1).encodeTLV())
        engineQueue.sync {
            pacer.sendNow(tlv)
            pacer.sendNow(tlv, unless: { true })
            pacer.sendNow(tlv, unless: { false })
        }
        let counters = pacer.counters // after every block queued above
        #expect(counters.immediateSent == 2 && counters.immediateDropped == 1)
        #expect(counters.immediateBytesSent == 2 * tlv.count)
        #expect(labels.withLock { $0 } == ["darko.host.bulk-pacer", "darko.host.bulk-pacer"])
        pacer.close()
    }

    // MARK: M3.5d The lease is not the sound's away

    /// The path's away (peer-to-peer Wi‑Fi, WAN, relayed) is the sound's only: it neither closes nor loosens the
    /// lease gate, and a menu press is stamped the same way, refused the same way once the lease ages out.
    @Test func m3_awayPath_neverTouchesTheInputLease() async throws {
        let rig = M3Rig("awayLease")
        rig.host.onMenuBarRequest = { request in DarkoMenuBarTree.answer(to: request, status: .noMenus) }
        try await rig.startAndAgree()
        let maxAge = try #require(rig.host.inputLeaseStatus?.maxAgeMs)
        rig.viewer.setAway(true)
        #expect(rig.viewer.isAway && rig.viewer.inputLeaseOpen)
        #expect(rig.host.inputLeaseStatus?.maxAgeMs == maxAge, "the age limit is the Host's link estimate alone")
        let invoke = try #require(DarkoMenuBarInvoke(token: 1, version: 1, appPID: 1, path: [1, 2], title: "A"))
        #expect(rig.viewer.sendMenuBarInvoke(invoke))
        rig.clock.advance(ms: UInt64(maxAge) + 1)
        #expect(!rig.viewer.sendMenuBarInvoke(invoke), "away or not, an aged-out lease refuses")
        #expect(rig.viewer.inputLeasePaused)
        rig.viewer.setAway(false)
        #expect(!rig.viewer.isAway && rig.viewer.inputLeasePaused, "home again doesn't reopen it either")
        rig.end()
    }

    // MARK: M3.6 Privacy Curtain

    /// `CURTAIN_SET` without the feature or a handler is `disabledOnHost` (the handler never asked); with both, the
    /// handler gets the set and the session's peer, its immediate answer goes with the set's `seq`, a nil answer waits
    /// for `sendCurtainState`, and the curtain's last state goes again (seq 0) after the next `EXT_HELLO`, unless
    /// `onFeaturesNegotiated` sent one.
    @Test func m3_curtain_gatingEchoAndPush() async throws {
        // No handler: disabledOnHost after EXT_HELLO, and as the answer.
        do {
            let rig = M3Rig("curtainNoHandler")
            var states: [DarkoCurtainState] = []
            rig.viewer.onCurtainState = { states.append($0) }
            try await rig.startAndAgree()
            let first = await waitUntil(rig.pair) { states.count == 1 }
            #expect(first)
            #expect(states == [DarkoCurtainState(seq: 0, active: false, status: .disabledOnHost)])
            #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 5, enabled: true)))
            let answered = await waitUntil(rig.pair) { states.count == 2 }
            #expect(answered)
            #expect(states.last == DarkoCurtainState(seq: 5, active: false, status: .disabledOnHost))
            #expect(rig.viewer.curtainState == states.last)
            rig.end()
        }

        // The feature off on the Host: a handler, never asked; the Viewer refuses to send; a raw one is refused.
        do {
            var options = M3Rig.options
            options.features.remove(.privacyCurtain)
            let rig = M3Rig("curtainOff", options: options)
            let calls = M3Calls()
            rig.host.onCurtainSet = { set, peer in
                calls.curtainSets.append((set, peer))
                return DarkoCurtainState(active: true, status: .active)
            }
            var states: [DarkoCurtainState] = []
            rig.viewer.onCurtainState = { states.append($0) }
            try await rig.startAndAgree()
            #expect(!rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 1, enabled: true)))
            rig.sendRaw(.curtainSet(DarkoCurtainSet(seq: 2, enabled: true)))
            let answered = await waitUntil(rig.pair) { states.count == 1 }
            #expect(answered)
            #expect(states == [DarkoCurtainState(seq: 2, active: false, status: .disabledOnHost)])
            #expect(calls.curtainSets.isEmpty)
            rig.end()
        }

        // With a handler: the stored state after EXT_HELLO, the immediate echo, the later push.
        let peer = DarkoPeer(address: "10.0.0.9", fingerprint: "ab:cd", isViewOnly: false)
        let rig = M3Rig("curtain", peer: peer)
        let calls = M3Calls()
        rig.host.onCurtainSet = { set, peer in
            calls.curtainSets.append((set, peer))
            guard !calls.answerLater else { return nil }
            // The policy's report carries no seq; the session sets it.
            return DarkoCurtainState(seq: 999, active: false, status: .off, flags: [.locksOnLift])
        }
        let lifted = DarkoCurtainState(seq: 3, active: false, status: .liftPending, flags: [.locksOnLift], epoch: 4,
                                       screens: 2)
        rig.host.sendCurtainState(lifted)   // before any session's EXT_HELLO: kept
        #expect(rig.host.curtainState == lifted)
        var states: [DarkoCurtainState] = []
        rig.viewer.onCurtainState = { states.append($0) }
        try await rig.startAndAgree()
        let first = await waitUntil(rig.pair) { states.count == 1 }
        #expect(first)
        var unasked = lifted
        unasked.seq = 0
        #expect(states == [unasked], "the curtain's last state, unasked, after EXT_HELLO")

        #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 7, enabled: true, hideLocalCursor: false)))
        let echoed = await waitUntil(rig.pair) { states.count == 2 }
        #expect(echoed)
        #expect(states.last == DarkoCurtainState(seq: 7, active: false, status: .off, flags: [.locksOnLift]))
        #expect(calls.curtainSets.first?.set == DarkoCurtainSet(seq: 7, enabled: true, hideLocalCursor: false))
        #expect(calls.curtainSets.first?.peer == peer, "the session's peer, for the policy's peerAllowed")

        // Exclusion confirmed later: pushed.
        let up = DarkoCurtainState(seq: 7, active: true, status: .active, flags: [.cursorHidden], epoch: 5, screens: 2)
        rig.host.sendCurtainState(up)
        let active = await waitUntil(rig.pair) { states.count == 3 }
        #expect(active)
        #expect(states.last == up && rig.viewer.curtainState == up)

        // A handler that answers later: nothing at once.
        calls.answerLater = true
        #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 8, enabled: false)))
        let askedAgain = await waitUntil(rig.pair) { calls.curtainSets.count == 2 }
        #expect(askedAgain)
        await rig.idle(0.1)
        #expect(states.count == 3)
        let down = DarkoCurtainState(seq: 8, active: false, status: .off, epoch: 5)
        rig.host.sendCurtainState(down)
        let later = await waitUntil(rig.pair) { states.count == 4 }
        #expect(later)
        #expect(states.last == down)
        #expect(rig.host.counters.curtainSetsReceived == 2 && rig.host.counters.curtainStatesSent == 4)
        rig.end()

        // `onFeaturesNegotiated` sends a fresh state: the session sends no other.
        let fresh = M3Rig("curtainFresh")
        fresh.host.onCurtainSet = { set, _ in DarkoCurtainState(seq: set.seq, active: false, status: .off) }
        fresh.host.onFeaturesNegotiated = { [weak host = fresh.host] features, _ in
            guard features.contains(.privacyCurtain) else { return }
            host?.sendCurtainState(DarkoCurtainState(active: false, status: .noPermission))
        }
        var freshStates: [DarkoCurtainState] = []
        fresh.viewer.onCurtainState = { freshStates.append($0) }
        try await fresh.startAndAgree()
        let one = await waitUntil(fresh.pair) { freshStates.count == 1 }
        #expect(one)
        await fresh.idle(0.1)
        #expect(freshStates == [DarkoCurtainState(active: false, status: .noPermission)])
        #expect(fresh.subsToViewer.filter { $0 == DarkoWire.Sub.curtainState }.count == 1)
        fresh.end()
    }

    // MARK: M3.7 Paths and Picture in Picture

    /// USB is home for the sound; peer-to-peer Wi‑Fi (AWDL) is away, as WAN, ICE and relayed paths are.
    @Test func m3_isAwayPath_usbHomeAndPeerToPeerAway() {
        #expect(!DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .usb, isRemotePath: false)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .peerToPeer, isRemotePath: false)))
        #expect(!DarkoViewerSession.isAwayPath(.directUDP))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .udp, isRemotePath: true)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .ice, isRemotePath: false)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .usb, route: .relayed, isRemotePath: false)))
    }

    /// `setPictureInPicture` reaches the output at once, and again at the next attach while it is active (a paused
    /// flag means nothing without it); the scene's foreground is left alone.
    @Test func m3_pictureInPicture_forwardsToPlayback() async {
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(audioEnabled: false, playback: playback)
        viewer.setPictureInPicture(active: true, paused: false)
        viewer.setPictureInPicture(active: true, paused: true)
        #expect(viewer.pictureInPictureActive && viewer.pictureInPicturePaused)
        #expect(playback.events == [.pictureInPicture(active: true, paused: false),
                                    .pictureInPicture(active: true, paused: true)])

        let queue = DispatchQueue(label: "test.engine.m3.pip")
        let pair = queue.sync { DarkoPair(queue: queue, width: 64, height: 64, video: false) }
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(Array(playback.events.suffix(3)) == [.started, .muted(false),
                                                     .pictureInPicture(active: true, paused: true)])
        viewer.setPictureInPicture(active: false, paused: true)
        #expect(!viewer.pictureInPictureActive && !viewer.pictureInPicturePaused)
        #expect(playback.events.last == .pictureInPicture(active: false, paused: false))
        viewer.detach()
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(!playback.events.suffix(2).contains { if case .pictureInPicture = $0 { true } else { false } },
                "not active: nothing re-applied")
        #expect(!playback.events.contains { if case .foreground = $0 { true } else { false } })
        viewer.detach()
    }
}

// MARK: - Rig

/// A Host session and a Viewer session on one in-memory pair, the darko and bulk streams forwarded to the Viewer, the
/// input lease on a shared virtual clock (it never ages unless the test moves it).
@MainActor
private final class M3Rig {
    static var options: DarkoHostSession.Options {
        var o = DarkoHostSession.Options.forTests
        o.inputLeaseAutoHeartbeat = false
        o.overviewChunkIntervalSeconds = 0.02
        return o
    }

    let queue: DispatchQueue
    let pair: DarkoPair
    let stream: TestDarkoStream
    let host: DarkoHostSession
    let viewer: DarkoViewerSession
    let clock: LeaseClock

    init(_ label: String, options: DarkoHostSession.Options = M3Rig.options, viewerFeatures: DarkoFeatures = .all,
         peer: DarkoPeer = DarkoPeer(), capturer: (any OverviewCapturing)? = nil) {
        let queue = DispatchQueue(label: "test.engine.m3.\(label)")
        let clock = LeaseClock()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, features: viewerFeatures,
                                        playback: RecordingPlayback())
        viewer.leaseClock = { clock.nowUS }
        let stream = TestDarkoStream(forward: { [weak viewer] data in
            viewer?.receiveDarkoStream(data, arrivalUS: HostClock.nowUS)
        }, bulkForward: { [weak viewer] data in
            viewer?.receiveDarkoBulkStream(data)
        })
        let pair = queue.sync { DarkoPair(queue: queue, width: 256, height: 256, video: false) }
        let host = DarkoHostSession(encodeQueue: queue, options: options, clock: { clock.nowUS },
                                    overviewCapturer: capturer, screenRecordingAllowed: { true })
        host.sessionBegan(darkoStream: stream, peer: peer)
        queue.sync { host.configure(engine: pair.host, darkoStream: stream) { _ in } }
        viewer.attach(engine: pair.viewer, queue: queue)
        self.queue = queue
        self.pair = pair
        self.stream = stream
        self.host = host
        self.viewer = viewer
        self.clock = clock
    }

    func start() {
        let pair = pair
        queue.sync { pair.start() }
        // The headless Viewer's first picture of the grid (the static desktop the checkpoint then stands for).
        viewer.pictureReady()
    }

    /// Starts, and waits for both sides to agree on the features (the Viewer's `EXT_HELLO` answered) and, with the
    /// lease in force, for its gate to open.
    func startAndAgree() async throws {
        start()
        let host = host, viewer = viewer
        let agreed = await waitUntil(pair) {
            host.viewerHello != nil && viewer.hostExtHello != nil && viewer.activeFeatures == host.activeFeatures
        }
        try #require(agreed, "EXT_HELLO both ways")
        try await openLease()
    }

    /// With the lease in force: the first lease, then a second (the unchanged desktop's checkpoint), the resync and
    /// its ack, so the Viewer's gate opens and the Host admits its stamps. Nothing without the lease.
    func openLease() async throws {
        let host = host, viewer = viewer
        guard viewer.activeFeatures.contains(.inputLease) else { return }
        let first = await waitUntil(pair) { viewer.inputLeaseCounters.leasesReceived >= 1 }
        try #require(first, "INPUT_LEASE after EXT_HELLO")
        heartbeat()
        let open = await waitUntil(pair) { viewer.inputLeaseOpen && host.inputLeaseStatus?.awaitingResync == false }
        try #require(open, "the lease gate open")
    }

    /// One lease heartbeat now, by hand.
    func heartbeat() {
        let host = host
        queue.sync { host.heartbeatInputLease() }
    }

    func end() {
        viewer.detach()
        host.sessionEnded()
    }

    func idle(_ seconds: Double) async {
        _ = await waitUntil(pair, timeout: seconds) { false }
    }

    /// One `DARKO_EXT` straight from the Viewer's engine, past the session's feature checks.
    func sendRaw(_ message: DarkoExtMessage) {
        let engine = pair.viewer
        queue.sync { engine.sendDarkoExtension(sub: message.sub, body: message.encodePayload()) }
    }

    /// The `DARKO_EXT` sub-ops the Viewer received, in order.
    var subsToViewer: [UInt8] {
        let pair = pair
        return queue.sync {
            pair.viewerReceived.compactMap { if case .darkoExtension(let sub, _) = $0 { sub } else { nil } }
        }
    }
}

/// What a test's handlers were asked (main).
@MainActor
private final class M3Calls {
    var requests: [DarkoMenuBarRequest] = []
    var invokes: [DarkoMenuBarInvoke] = []
    var negotiated: [DarkoFeatures] = []
    var curtainSets: [(set: DarkoCurtainSet, peer: DarkoPeer)] = []
    /// The curtain handler answers later (nil now).
    var answerLater = false
}

/// A press handler's state (main): an optional hold, its pre-press verdicts, and the presses it made.
@MainActor
private final class M3Press {
    var hold: M3Gate?
    var verdicts: [DarkoMenuOutcome?] = []
    var pressed: [UInt16] = []
}

/// Holds handlers back until `open()` (main).
@MainActor
private final class M3Gate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var waiters = 0

    func wait() async {
        guard !isOpen else { return }
        waiters += 1
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        isOpen = true
        let waiting = continuations
        continuations = []
        for c in waiting { c.resume() }
    }
}

private enum M3Menus {
    /// A top level of three menus (well under 8 KiB).
    static func top(token: UInt16, version: UInt32, appPID: Int32) -> DarkoMenuBarTree {
        DarkoMenuBarTree(token: token, version: version, appPID: appPID, app: "TextEdit",
                         bundleID: "com.apple.TextEdit",
                         items: [DarkoMenuBarItem(index: 1, flags: .submenu, title: "File"),
                                 DarkoMenuBarItem(index: 2, flags: .submenu, title: "Edit"),
                                 DarkoMenuBarItem(index: 3, flags: .submenu, title: "Format")])!
    }

    /// A 600-font menu: 500 items kept (the rest in `more`), about 23 KiB, so it rides the bulk stream.
    static func bigMenu(token: UInt16, version: UInt32, appPID: Int32) -> DarkoMenuBarTree {
        let items: [DarkoMenuBarItem] = (0..<600).map { (i: Int) -> DarkoMenuBarItem in
            let flags: DarkoMenuItemFlags = i % 50 == 49 ? .disabled : []
            let mark: String = i == 3 ? "✓" : ""
            let key: String = i < 9 ? "⌥⌘" + String(i) : ""
            return DarkoMenuBarItem(index: UInt16(i), flags: flags, mark: mark,
                                    title: "Font family number " + String(i) + " — Regular", key: key)
        }
        return DarkoMenuBarTree.fitting(token: token, version: version, appPID: appPID, path: [3], app: "TextEdit",
                                        bundleID: "com.apple.TextEdit", items: items)!
    }
}

// MARK: - Fable review §1.6 and §2: the bulk pacer's bounds, View Only before the lease gate

extension DarkoEngineTests {
    /// A Viewer that asks again as soon as each round is answered, and never cancels: what the Host has queued for
    /// the bulk stream stays bounded (ported from the review's `review_bulkPacer_queueIsBounded`). Every request is
    /// answered, `sending` (a newer snapshot of a screen replacing one still waiting) or `busy` at the caps.
    @Test func fable_bulkPacer_queueIsBounded() async throws {
        let imageBytes = 500_000
        let capturer = FakeCapturer(displays: [1, 2, 3], imageBytes: imageBytes)
        let rig = M3Rig("fable-pacer", capturer: capturer)
        var answered = 0, busy = 0
        rig.viewer.onOverviewState = {
            if $0.status == .sending || $0.status == .busy { answered += 1 }
            if $0.status == .busy { busy += 1 }
        }
        try await rig.startAndAgree()
        let rounds = 40
        var mostQueued = 0, mostBytes = 0
        for seq in 1...rounds {
            #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: UInt16(seq), maxSide: 960, quality: 100)))
            let done = await waitUntil(rig.pair, timeout: 10) { answered >= seq * 3 }
            #expect(done, "round \(seq)")
            mostQueued = max(mostQueued, rig.host.bulkPacer?.queuedThumbnails ?? 0)
            mostBytes = max(mostBytes, rig.host.bulkPacer?.queuedBytes ?? 0)
        }
        let counters = try #require(rig.host.bulkPacer?.counters)
        // At most one being sent and one waiting per screen.
        #expect(mostQueued <= 6, "the pacer held \(mostQueued) thumbnails")
        #expect(mostBytes <= DarkoStreamBulkPacer.defaultMaxQueuedBytes, "the pacer held \(mostBytes) B")
        #expect(counters.thumbnailsCoalesced > 0, "\(counters)")
        #expect(counters.thumbnailsRefused == rig.host.counters.overviewRequestsBusy && busy == counters.thumbnailsRefused)
        rig.end()
    }

    /// The pacer on its own: a newer thumbnail of a screen replaces, in place, one that has not started; the caps
    /// refuse (`busy`) and nothing of a refused one is held; one entry always fits an empty queue; nothing after
    /// `close()`.
    @Test func fable_bulkPacer_capsAndCoalescing() throws {
        func chunks(_ seq: UInt16, display: UInt32, bytes: Int) throws -> [OverviewThumbChunk] {
            try #require(OverviewThumbChunk.chunks(of: FakeCapturer.image(displayID: display, bytes: bytes), seq: seq,
                                                   displayID: display, width: 64, height: 64, format: .jpeg,
                                                   capturedAtUS: 1))
        }
        let sent = OSAllocatedUnfairLock<Int>(initialState: 0)
        // A long interval: the first chunk of the head goes at once, the rest wait.
        let pacer = DarkoStreamBulkPacer(interval: 60, maxQueuedBytes: 100_000, maxQueuedEntries: 3,
                                         send: { _ in sent.withLock { $0 += 1 } })
        #expect(pacer.enqueue(try chunks(1, display: 1, bytes: 20_000), coalesceKey: "overview:1") == .queued)
        let deadline = Date().addingTimeInterval(5)
        while pacer.counters.chunksSent < 1, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
        #expect(pacer.counters.chunksSent == 1, "the head has started")
        // The head has started, so a newer one of the same screen waits behind it…
        #expect(pacer.enqueue(try chunks(2, display: 1, bytes: 20_000), coalesceKey: "overview:1") == .queued)
        // …and the next replaces that one in place.
        #expect(pacer.enqueue(try chunks(3, display: 1, bytes: 30_000), coalesceKey: "overview:1") == .coalesced)
        #expect(pacer.queuedThumbnails == 2)
        let bytesBefore = pacer.queuedBytes
        #expect(bytesBefore > 30_000 && bytesBefore < 30_000 + 20_000 + 2_000)
        // Entries cap: a third screen fits, a fourth doesn't.
        #expect(pacer.enqueue(try chunks(4, display: 2, bytes: 10_000), coalesceKey: "overview:2") == .queued)
        #expect(pacer.enqueue(try chunks(5, display: 3, bytes: 1_000), coalesceKey: "overview:3") == .busy)
        // Bytes cap: a replacement that would pass it is refused, and the one it would have replaced stays.
        #expect(pacer.enqueue(try chunks(6, display: 2, bytes: 90_000), coalesceKey: "overview:2") == .busy)
        #expect(pacer.queuedThumbnails == 3)
        var counters = pacer.counters
        #expect(counters.thumbnailsQueued == 3 && counters.thumbnailsCoalesced == 1 && counters.thumbnailsRefused == 2)
        // Cancelling makes room again.
        pacer.cancel(seq: 4)
        #expect(pacer.enqueue(try chunks(7, display: 3, bytes: 1_000), coalesceKey: "overview:3") == .queued)
        pacer.cancel(seq: DarkoOverviewCancel.all)
        #expect(pacer.queuedThumbnails == 0 && pacer.queuedBytes == 0)
        // One entry always fits an empty queue, whatever its size.
        let small = DarkoStreamBulkPacer(interval: 60, maxQueuedBytes: 1_000, maxQueuedEntries: 1, send: { _ in })
        #expect(small.enqueue(try chunks(1, display: 1, bytes: 50_000)) == .queued)
        #expect(small.enqueue(try chunks(2, display: 2, bytes: 10)) == .busy)
        small.close()
        #expect(small.enqueue(try chunks(3, display: 3, bytes: 10)) == .closed)
        #expect(small.enqueue([]) == .empty)
        pacer.close()
        counters = pacer.counters
        #expect(counters.thumbnailsCancelled == 4)   // seq 4, then 1, 3 and 7
    }

    /// Whole TLVs at once (`sendNow`): a newer one with the same key drops an older one not yet written; those in
    /// flight are capped.
    @Test func fable_bulkPacer_sendNowCoalescesAndIsBounded() throws {
        let written = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let pacer = DarkoStreamBulkPacer(maxQueuedBytes: 1_000_000, maxQueuedEntries: 4,
                                         send: { data in written.withLock { $0.append(data.count) } })
        let hold = DispatchSemaphore(value: 0)
        // Hold the pacer's queue so nothing is written while the TLVs queue up.
        #expect(pacer.sendNow(Data([1]), unless: { hold.wait(); return false }) == .queued)
        #expect(pacer.sendNow(Data([2, 2]), coalesceKey: "menu:top") == .queued)
        #expect(pacer.sendNow(Data([3, 3, 3]), coalesceKey: "menu:top") == .coalesced)
        #expect(pacer.sendNow(Data([4, 4, 4, 4])) == .queued)
        #expect(pacer.sendNow(Data([5])) == .busy, "four in flight already")
        hold.signal()
        let counters = pacer.counters
        #expect(counters.immediateSent == 3 && counters.immediateCoalesced == 1 && counters.immediateRefused == 1)
        #expect(counters.immediateBytesSent == 1 + 3 + 4)
        pacer.close()
        #expect(pacer.sendNow(Data([6])) == .closed)
    }

    /// A View Only peer's INPUT is refused before the lease gate tracks it: however many distinct buttons it
    /// presses, nothing is held (ported from the review's `review_inputLease_heldTrackingIsBoundedForViewOnlyPeer`).
    @Test func fable_inputLease_viewOnlyPeerIsRefusedBeforeTracking() async throws {
        let rig = M3Rig("fable-held", peer: DarkoPeer(isViewOnly: true))
        rig.host.isPeerViewOnly = { _ in true }
        try await rig.startAndAgree()
        let n = 2_000
        let before = rig.host.counters.inputsRefused
        for i in 0 ..< n {
            if i % 2 == 0 {
                rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 5, y: 5, a: 1, b: 1_000 + i)
            } else {
                rig.viewer.sendInput(kind: DarkoInputKind.keyDown, x: 100_000 + i, y: 0, a: 0, b: 0)
            }
        }
        let refused = await waitUntil(rig.pair, timeout: 60) { rig.host.counters.inputsRefused >= before + n }
        #expect(refused)
        #expect(rig.host.counters.inputsAdmitted == 0)
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        #expect(rig.host.inputLeaseStatus?.heldKeys.isEmpty == true)
        #expect((rig.host.inputDropReasons[.viewOnly] ?? 0) >= n)
        rig.end()
    }

    /// The Host app switches the key to View Only mid-press: the held button is let go of at once, and from then on
    /// nothing is tracked.
    @Test func fable_inputLease_switchToViewOnlyMidPressReleases() async throws {
        @MainActor final class Flag { var value = false }
        let rig = M3Rig("fable-midpress")
        let viewOnly = Flag()
        rig.host.isPeerViewOnly = { _ in viewOnly.value }
        try await rig.startAndAgree()
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 9, y: 9, a: 1, b: 0))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldButtons == [0] }
        try #require(held)
        let releasedBefore = rig.host.counters.syntheticReleasesInjected
        viewOnly.value = true
        rig.host.isPeerViewOnly = { _ in viewOnly.value }   // the Host app's hook set again (or asked at the next INPUT)
        let released = await waitUntil(rig.pair) {
            rig.host.inputLeaseStatus?.heldButtons.isEmpty == true
                && rig.host.counters.syntheticReleasesInjected == releasedBefore + 1
        }
        #expect(released)
        rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 9, y: 9, a: 1, b: 1)
        let refused = await waitUntil(rig.pair) { (rig.host.inputDropReasons[.viewOnly] ?? 0) >= 1 }
        #expect(refused && rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        rig.end()
    }
}

// MARK: - Fable review: Strict Lossless on a stock Host without a lossless keyframe

extension DarkoEngineTests {
    /// Fable's `review_S_stockHostStrictStaysHiddenWithoutAKeyframe`: a Strict Lossless dial without video to a stock
    /// Host that paints the screen exactly but never applies a lossless keyframe must not stay hidden (and keep
    /// input closed) for good. Past `strictKeyframeGraceSeconds` (3 s by default, shortened here) the picture shows.
    @Test func fable_strict_stockHostWithoutAKeyframeShowsAfterTheGrace() async {
        let queue = DispatchQueue(label: "test.engine.review.s")
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        #expect(viewer.strictKeyframeGraceSeconds == 3.0)
        viewer.strictKeyframeGraceSeconds = 0.3
        let decoders = viewer.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: true)
        #expect(decoders.caps == 0, "Strict against a known stock Host: no video offered")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: decoders) }
        viewer.attach(engine: pair.viewer, queue: queue)
        var rng = SplitMix64(seed: 0x5EED)
        queue.sync {
            pair.start()
            pair.frame.fillRandom(&rng)
            pair.encodeFrame()
        }
        let settled = queue.sync { pair.settle() }
        await drainMain()
        #expect(viewer.isBestEffortStrictLossless)
        let shown = await waitUntil(pair, timeout: 5) { !viewer.shouldHidePictureUntilExactKeyframe }
        let exact = queue.sync { pair.canvasMatchesFrame() }
        #expect(settled && exact, "the Viewer's canvas is the Mac's screen, pixel for pixel")
        #expect(shown, "an exact picture must not stay hidden")
        #expect(viewer.keyframeAppliedSinceHello || viewer.keyframeWaitTimedOut)
        #expect(!viewer.shouldBlockInput)
        viewer.detach()
        #expect(!viewer.keyframeWaitTimedOut, "reset with the connection")
    }

    /// The grace starts at each HELLO and is void once the session moves on: a detach before it ends leaves the
    /// next connection's picture hidden for its own keyframe.
    @Test func fable_strict_keyframeGraceIsPerConnection() async {
        let queue = DispatchQueue(label: "test.engine.review.s2")
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        viewer.strictKeyframeGraceSeconds = 1.0
        let decoders = viewer.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: true)
        let first = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: decoders) }
        viewer.attach(engine: first.viewer, queue: queue)
        queue.sync { first.start() }
        await drainMain()
        #expect(viewer.shouldHidePictureUntilExactKeyframe && viewer.shouldBlockInput, "nothing encoded yet")
        viewer.detach()
        let again = viewer.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: true) // each dial asks
        let second = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: again) }
        viewer.attach(engine: second.viewer, queue: queue)
        try? await Task.sleep(for: .milliseconds(600))
        queue.sync { second.start() }
        await drainMain()
        #expect(viewer.shouldHidePictureUntilExactKeyframe)
        // The first connection's grace has ended by now: it must not reveal the second's picture.
        try? await Task.sleep(for: .milliseconds(600))
        await drainMain()
        #expect(viewer.shouldHidePictureUntilExactKeyframe && !viewer.keyframeWaitTimedOut)
        var shown = false
        for _ in 0..<250 where !shown {
            try? await Task.sleep(for: .milliseconds(20))
            await drainMain()
            shown = !viewer.shouldHidePictureUntilExactKeyframe
        }
        #expect(shown && viewer.keyframeWaitTimedOut, "its own grace still shows it, best effort")
        viewer.detach()
    }
}
