import Foundation
import Testing
import os
import GlassActWire
import GlassActCore
import GlassActTransport
import DarkoCore
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

// The menu bar and the Privacy Curtain negotiated (0xFF, and an M2 peer's 0x3F), the menu bar's refusals, its inline
// and bulk trees, late answers dropped, the bulk pacer, View Only peers, the curtain's gate, echo and pushes, away
// paths, Picture in Picture's sound, and Strict Lossless on a stock Host. In the same serialized suite as the others.
extension DarkoEngineTests {
    // MARK: Negotiation

    /// Both bits in `.all` (0x1FF): with every bit on both sides the menu bar and the curtain are in force and the
    /// Host's `CURTAIN_STATE` follows its `EXT_HELLO`; with either bit missing on either side, or an M2 peer (0x3F) on
    /// either side, that feature is off: nothing of it is sent, and the Viewer's calls refuse.
    @Test func m3_extHello_menuBarAndCurtainBits() async throws {
        #expect(DarkoFeatures.all.rawValue == 0x1FF)
        #expect(DarkoFeatures.menuBar.rawValue == 0x40 && DarkoFeatures.privacyCurtain.rawValue == 0x80)
        let m2 = DarkoFeatures(rawValue: 0x3F)
        let m3: DarkoFeatures = [.menuBar, .privacyCurtain]
        // (Host offers, Viewer offers)
        var cases: [(host: DarkoFeatures, viewer: DarkoFeatures, label: Comment)] = [
            (.all, .all, "0xFF both"),
            (.all, m2, "M2 Viewer"),
            (m2, .all, "M2 Host"),
        ]
        for bit in [DarkoFeatures.menuBar, .privacyCurtain] {
            cases.append((DarkoFeatures.all.subtracting(bit), .all, "bit \(bit.rawValue) missing on the Host"))
            cases.append((.all, DarkoFeatures.all.subtracting(bit), "bit \(bit.rawValue) missing on the Viewer"))
        }
        for c in cases {
            var options = Rig.options
            options.features = c.host
            let want = c.host.intersection(c.viewer)
            let rig = Rig("hello", options: options, viewerFeatures: c.viewer)
            var requests = 0
            var negotiated: [DarkoFeatures] = []
            rig.host.onMenuBarRequest = { request in
                requests += 1
                return DarkoMenuBarTree.answer(to: request, status: .noMenus)
            }
            rig.host.onFeaturesNegotiated = { features, _ in negotiated.append(features) }
            rig.start()
            #expect(await rig.until {
                rig.viewer.activeFeatures == want && rig.host.activeFeatures == want && !negotiated.isEmpty
            }, c.label)
            #expect(negotiated == [want], "onFeaturesNegotiated once, with the features in force")
            if c.host == m2 || c.viewer == m2 {
                #expect(want == m2 && want.isDisjoint(with: m3), "an M2 peer keeps both off")
            }
            try await rig.openLease() // a press goes only through an open lease gate
            await rig.idle(0.1)
            let curtain = want.contains(.privacyCurtain)
            #expect((rig.toViewer(DarkoCurtainState.sub) > 0) == curtain, c.label)
            #expect(rig.viewer.curtainState
                    == (curtain ? DarkoCurtainState(seq: 0, active: false, status: .disabledOnHost) : nil),
                    "no curtain handler on this Host")
            let menuBar = want.contains(.menuBar)
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)) == menuBar, c.label)
            #expect(rig.viewer.sendMenuBarInvoke(try M3Menus.invoke(2, version: 1, appPID: 1)) == menuBar, c.label)
            #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 1, enabled: true)) == curtain, c.label)
            if menuBar {
                #expect(await rig.until { requests == 1 }, c.label)
            } else {
                await rig.idle(0.1)
                #expect(requests == 0 && rig.toHost(DarkoMenuBarRequest.sub) == 0, c.label)
            }
            rig.end()
        }
    }

    // MARK: Menu bar: not offered

    /// A Host without the menu bar in force, or without a handler, answers `notOffered` itself: a request gets an
    /// empty tree echoing its token, version and path; a press, a result echoing its token and version.
    @Test func m3_menuBar_notOfferedWithoutFeatureOrHandler() async throws {
        for withFeature in [false, true] {
            var options = Rig.options
            if !withFeature { options.features.remove(.menuBar) }
            let rig = Rig("notOffered", options: options)
            let calls = M3Calls()
            if !withFeature { calls.answer(rig) }   // a handler, but the feature is off: never asked
            try await rig.startAndOpen()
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
            #expect(await rig.until { rig.trees.count == 1 && rig.results.count == 1 }, "withFeature \(withFeature)")
            #expect(rig.trees.first == DarkoMenuBarTree.answer(to: request, status: .notOffered))
            #expect(rig.trees.first?.kind == .menu && rig.trees.first?.items.isEmpty == true)
            #expect(rig.results.first == DarkoMenuBarResult(token: 42, version: 3, outcome: .notOffered))
            #expect(calls.requests.isEmpty && calls.invokes.isEmpty, "never asked")
            rig.end()
        }
    }

    // MARK: Menu bar: inline and bulk

    /// A small tree rides `DARKO_EXT 0x61`; one over 8 KiB rides the bulk stream whole as TLV `0x20`
    /// (`sendNow`), past the All Screens chunks queued ahead of it, and reaches `onMenuBarTree` while they still go;
    /// the thumbnails still arrive whole after it, and never show the windows the curtain asked to leave out.
    @Test func m3_menuBar_inlineAndBulkPastQueuedThumbnails() async throws {
        let capturer = FakeCapturer(displays: [1, 2], imageBytes: 500_000)
        let rig = Rig("routing", capturer: capturer)
        rig.host.thumbnailer.excludedWindowIDs = { [501, 502] }
        let big = M3Menus.bigMenu(token: 0, version: 9, appPID: 4242)
        let small = M3Menus.top(token: 0, version: 9, appPID: 4242)
        #expect(small.encodedLength + 1 <= DarkoMenuWire.inlineLimit)
        #expect(big.encodedLength + 1 > DarkoMenuWire.inlineLimit)
        #expect(big.items.count == DarkoMenuWire.maxMenuItems && big.more == 100)
        rig.host.onMenuBarRequest = { request in request.isTopLevel ? small : big }
        try await rig.startAndOpen()

        // Small: inline.
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        #expect(await rig.until { rig.trees.count == 1 })
        var expectedTop = small
        expectedTop.token = 1
        #expect(rig.trees.first == expectedTop, "the request's token on the Host's tree")
        #expect(rig.toViewer(DarkoMenuBarTree.sub) == 1 && rig.stream.bulkSent.isEmpty)

        // Thumbnails queued (two of 62 chunks each, 20 ms apart: about 2.5 s), then a big menu.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)))
        #expect(await rig.until { rig.stream.thumbChunks.count >= 3 })
        #expect(rig.viewer.sendMenuBarRequest(try #require(DarkoMenuBarRequest(token: 2, version: 9, path: [3],
                                                                               title: "Format"))))
        #expect(await rig.until { rig.trees.count == 2 })
        var expectedBig = big
        expectedBig.token = 2
        #expect(rig.trees.last == expectedBig, "the same tree, whole, from the bulk stream")
        #expect(rig.thumbs.isEmpty && rig.stream.thumbChunks.count < 62, "ahead of the thumbnails still queued")
        #expect(rig.toViewer(DarkoMenuBarTree.sub) == 1, "not inline")
        #expect(rig.stream.bulkTrees == [expectedBig])
        #expect(rig.stream.sent.allSatisfy { !rig.stream.bulkSent.contains($0) }, "never on the darko stream")

        // The thumbnails go on, whole, around it.
        #expect(await rig.until(timeout: 20) { rig.thumbs.count == 2 })
        #expect(rig.thumbs.map(\.image) == [FakeCapturer.image(displayID: 1, bytes: 500_000),
                                            FakeCapturer.image(displayID: 2, bytes: 500_000)])
        #expect(!capturer.excludedWindowSets.isEmpty && capturer.excludedWindowSets.allSatisfy { $0 == [501, 502] })
        rig.end()
    }

    // MARK: Menu bar: late answers

    /// A handler's answer that comes after its connection ended (a reconnect while the menu was read or the item
    /// pressed) is dropped, never sent to the next connection.
    @Test func m3_menuBar_lateAnswerForOldConnectionDropped() async throws {
        let rig = Rig("late")
        let gate = Gate()
        var answered = 0
        rig.host.onMenuBarRequest = { request in
            await gate.wait()
            answered += 1
            return DarkoMenuBarTree.answer(to: request, status: .ok)
        }
        rig.host.onMenuBarInvoke = { invoke in
            await gate.wait()
            answered += 1
            return DarkoMenuBarResult(answering: invoke, outcome: .pressed)
        }
        try await rig.startAndOpen()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 5)))
        #expect(rig.viewer.sendMenuBarInvoke(try M3Menus.invoke(6, version: 1, appPID: 9)))
        #expect(await rig.until { gate.waiters == 2 }, "both handlers asked")

        // The connection ends and a new one begins while they wait.
        rig.host.sessionEnded()
        let next = TestDarkoStream()
        rig.host.sessionBegan(darkoStream: next, peer: DarkoPeer())
        gate.open()
        #expect(await rig.until { answered == 2 })
        await rig.idle(0.1)
        #expect(rig.trees.isEmpty && rig.results.isEmpty)
        #expect(rig.toViewer(DarkoMenuBarTree.sub) == 0 && rig.toViewer(DarkoMenuBarResult.sub) == 0)
        #expect(next.bulkSent.isEmpty)
        rig.end()
    }

    // MARK: Menu bar: the session's own refusals

    /// Before any handler (so before any accessibility call): a view-only key or an agent gets `notAllowed`, a
    /// locked Mac `locked`, and a press naming a version or app other than the last tree shown `changed`. A press
    /// that passes is the handler's, answered with the invoke's token and version; a pushed top level goes with token
    /// 0 and moves the version a press must name.
    @Test func m3_menuBar_viewOnlyLockedAndStaleRefusals() async throws {
        for peer in [DarkoPeer(isViewOnly: true), DarkoPeer(isAgent: true)] {
            let rig = Rig("notAllowed", peer: peer)
            let calls = M3Calls()
            calls.answer(rig)
            try await rig.startAndOpen()
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
            #expect(rig.viewer.sendMenuBarInvoke(try M3Menus.invoke(2, version: 1, appPID: 9)))
            #expect(await rig.until { rig.trees.count == 1 && rig.results.count == 1 })
            #expect(rig.trees.first?.status == .notAllowed && rig.trees.first?.token == 1)
            #expect(rig.results.first == DarkoMenuBarResult(token: 2, version: 1, outcome: .notAllowed))
            #expect(!rig.host.pushMenuBarTop(M3Menus.top(token: 0, version: 1, appPID: 9)), "no pushes either")
            #expect(calls.requests.isEmpty && calls.invokes.isEmpty)
            rig.end()
        }

        // A peer's certificate doesn't carry Glass Act's per-key View Only approval, which lives in `AgentAccess` and
        // can change mid-session (`isPeerViewOnly`).
        do {
            let rig = Rig("dynamicViewOnly")
            let viewOnly = Flag(true)
            rig.host.isPeerViewOnly = { _ in viewOnly.value }
            let press = M3Press(rig, version: 3, appPID: 77)
            let hold = Gate()
            press.hold = hold
            try await rig.startAndOpen()

            // Blocked while View Only is on: 0 handler calls, no pushes.
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
            #expect(rig.viewer.sendMenuBarInvoke(try press.choose(2)))
            #expect(await rig.until { rig.trees.count == 1 && rig.results.count == 1 })
            #expect(rig.trees.first?.status == .notAllowed)
            #expect(rig.results.first?.outcome == .notAllowed)
            #expect(!rig.host.pushMenuBarTop(M3Menus.top(token: 0, version: 3, appPID: 77)))
            #expect(press.requests.isEmpty && press.invokes.isEmpty)

            // Granted mid-session: top level works, invoke enters handler, then revoked before AXPress -> `notAllowed`.
            viewOnly.value = false
            press.hold = nil
            #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 3)))
            #expect(await rig.until { rig.trees.count == 2 })
            #expect(rig.trees.last?.status == .ok)
            press.hold = hold
            #expect(rig.viewer.sendMenuBarInvoke(try press.choose(4)))
            #expect(await rig.until { hold.waiters == 1 })
            viewOnly.value = true
            hold.open()
            #expect(await rig.until { rig.results.count == 2 })
            #expect(press.verdicts == [.notAllowed])
            #expect(rig.results.last?.outcome == .notAllowed)
            rig.end()
        }

        let rig = Rig("refusals")
        let calls = M3Calls()
        calls.tree = M3Menus.top(token: 999, version: 7, appPID: 4242)
        calls.result = DarkoMenuBarResult(token: 999, version: 12_345, outcome: .pressed, note: "ok")
        calls.answer(rig)
        try await rig.startAndOpen()

        // Locked: refused without asking.
        rig.host.screenLockChanged(true)
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        #expect(rig.viewer.sendMenuBarInvoke(try M3Menus.invoke(2, version: 7, appPID: 4242)))
        #expect(await rig.until { rig.trees.count == 1 && rig.results.count == 1 })
        #expect(rig.trees.last?.status == .locked && rig.trees.last?.token == 1)
        #expect(rig.results.last == DarkoMenuBarResult(token: 2, version: 7, outcome: .locked))
        #expect(calls.requests.isEmpty && calls.invokes.isEmpty)
        rig.host.screenLockChanged(false)

        // The top level shown: version 7 of app 4242, with the request's token whatever the handler said.
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 3)))
        #expect(await rig.until { rig.trees.count == 2 })
        #expect(rig.trees.last?.token == 3 && rig.trees.last?.version == 7 && rig.trees.last?.appPID == 4242)

        // Stale version, then another app: changed, without asking.
        func press(_ token: UInt16, version: UInt32, appPID: Int32) async throws -> DarkoMenuBarResult? {
            let before = rig.results.count
            #expect(rig.viewer.sendMenuBarInvoke(try M3Menus.invoke(token, version: version, appPID: appPID)))
            #expect(await rig.until { rig.results.count == before + 1 })
            return rig.results.last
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
        #expect(await rig.until { rig.trees.count == 3 })
        #expect(rig.trees.last?.token == 0 && rig.trees.last?.version == 8)
        #expect(!rig.host.pushMenuBarTop(M3Menus.bigMenu(token: 0, version: 8, appPID: 4242)), "only a top level")
        #expect(try await press(7, version: 7, appPID: 4242)?.outcome == .changed)
        #expect(try await press(8, version: 8, appPID: 4242)?.outcome == .pressed)
        #expect(calls.invokes.map(\.token) == [6, 8])
        rig.end()
    }

    // MARK: Menu bar: the press's lease stamp

    /// With the input lease in force a press is stamped where it is chosen, with the lease the Viewer holds then, and
    /// passes only through an open gate: closed (no lease yet, or "Connection paused"), `sendMenuBarInvoke` is false
    /// at once and nothing goes. The Host checks the stamp at receipt and again right before the press
    /// (`canCommitMenuInvoke`): a press whose lease aged out on the Host's clock while the handler worked, or whose
    /// generation moved (a display switch), is `late` and never made; so is one arriving with a stale or missing stamp.
    @Test func m3_menuBar_invokeLeaseStampedAtSelectionAndRecheckedBeforePress() async throws {
        let rig = Rig("invokeLease")
        let press = M3Press(rig)

        // Agreed, but the gate isn't open yet (one lease, no checkpoint): the press is refused here, unsent.
        rig.start()
        try #require(await rig.until {
            rig.viewer.activeFeatures.contains(.inputLease) && rig.viewer.activeFeatures.contains(.menuBar)
                && rig.host.viewerHello != nil && rig.viewer.inputLeaseCounters.leasesReceived >= 1
        })
        #expect(!rig.viewer.inputLeaseOpen)
        #expect(!rig.viewer.sendMenuBarInvoke(try press.choose(1)), "closed gate: refused at once")
        #expect(rig.viewer.inputLeaseCounters.menuInvokesRefused == 1)
        try await rig.openLease()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 2)))
        #expect(await rig.until { rig.trees.count == 1 })
        #expect(rig.toHost(DarkoMenuBarInvoke.sub) == 0, "the refused press never reached the Host")

        // Open: stamped with the Viewer's lease now, and made.
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(rig.viewer.sendMenuBarInvoke(try press.choose(3)))
        #expect(await rig.until { rig.results.count == 1 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 3, version: 7, outcome: .pressed))
        let first = try #require(press.invokes.first)
        #expect(first.leaseGeneration == UInt32(status.generation) && first.leaseToken != 0)
        #expect(press.pressed == [3])
        #expect(rig.host.canCommitMenuInvoke(first) == .late, "answered: no longer in flight")

        // The handler is slow and the lease ages out on the Host's clock meanwhile: late, never pressed.
        let slow = try await press.hold(4)
        let inFlight = try #require(press.invokes.last)
        #expect(rig.host.canCommitMenuInvoke(inFlight) == nil, "fresh while in flight")
        rig.clock.advance(ms: 1_000)
        slow.open()
        #expect(await rig.until { rig.results.count == 2 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 4, version: 7, outcome: .late))
        #expect(press.pressed == [3] && rig.host.inputDropFields() == "in_drop_menu_late=1")

        // The Viewer's own lease aged out too: "Connection paused", and a press is refused unsent.
        #expect(!rig.viewer.sendMenuBarInvoke(try press.choose(5)))
        #expect(rig.viewer.inputLeasePaused && rig.viewer.inputLeaseCounters.menuInvokesRefused == 2)

        // A Viewer that sends anyway: a stale stamp, or none, is late at receipt, before the handler.
        let invokesBefore = press.invokes.count
        var stale = try press.choose(6)
        stale.leaseGeneration = first.leaseGeneration
        stale.leaseToken = first.leaseToken
        rig.sendRaw(.menuBarInvoke(stale))
        rig.sendRaw(.menuBarInvoke(try press.choose(7)))
        #expect(await rig.until { rig.results.count == 4 })
        #expect(rig.results.suffix(2).map(\.outcome) == [.late, .late] && rig.results.suffix(2).map(\.token) == [6, 7])
        #expect(press.invokes.count == invokesBefore, "never asked")
        #expect(rig.host.inputDropFields() == "in_drop_menu_late=2")

        // The link is back: fresh leases and the checkpoint reopen the gate, and a press is made again.
        try await press.reopenLease()
        press.hold = nil
        #expect(rig.viewer.sendMenuBarInvoke(try press.choose(8)))
        #expect(await rig.until { rig.results.count == 5 })
        #expect(rig.results.last?.outcome == .pressed && press.pressed == [3, 8])

        // A display switch while the handler works: the generation moves, the press is late.
        let switching = try await press.hold(9)
        let generation = rig.host.inputLeaseStatus?.generation ?? 0
        rig.host.invalidateInputGeneration(reason: .displaySwitch)
        #expect(await rig.until { rig.host.inputLeaseStatus?.generation == generation &+ 1 })
        switching.open()
        #expect(await rig.until { rig.results.count == 6 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 9, version: 7, outcome: .late))
        #expect(press.pressed == [3, 8] && rig.host.inputDropFields() == "in_drop_menu_late=1")
        rig.end()
    }

    /// The Host's own walk to the item ages nothing on a live link: a press the handler holds for 650 ms while the
    /// heartbeats and their echoes keep coming (its stamp now past the 600 ms admission limit) is still made. A
    /// blackout of the same length (no echoes) makes it `late`, and the Mac locking during the walk `locked`.
    @Test func m3_menuBar_slowWalkOnALiveLinkStillPresses() async throws {
        let rig = Rig("slowWalk")
        let press = M3Press(rig)
        /// 650 ms of the handler's walk: with `live`, a heartbeat every 130 ms, each echoed back to the Host.
        func walk(live: Bool) async {
            for _ in 0 ..< 5 {
                rig.clock.advance(ms: 130)
                guard live else { continue }
                rig.heartbeat()
                #expect(await rig.until { rig.host.inputLeaseStatus?.lastViewerEchoUS == rig.clock.nowUS })
            }
        }
        try await rig.startAndOpen()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        #expect(await rig.until { rig.trees.count == 1 })
        #expect(rig.host.inputLeaseStatus?.admissionLimitMs == 600)

        // A live link: made.
        let walking = try await press.hold(2)
        await walk(live: true)
        walking.open()
        #expect(await rig.until { rig.results.count == 1 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 2, version: 7, outcome: .pressed))
        #expect(press.pressed == [2] && rig.host.inputDropFields() == "")

        // A blackout during the walk: late, never pressed.
        let walkingDark = try await press.hold(3)
        await walk(live: false)
        walkingDark.open()
        #expect(await rig.until { rig.results.count == 2 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 3, version: 7, outcome: .late))
        #expect(press.pressed == [2] && rig.host.inputDropFields() == "in_drop_menu_late=1")
        #expect(await rig.until { rig.viewer.inputLeasePaused }, "the Viewer's own lease aged out too")

        // The link is back; the Mac locks during a live walk: locked, never pressed.
        try await press.reopenLease()
        let walkingLocked = try await press.hold(4)
        await walk(live: true)
        rig.host.screenLockChanged(true)
        walkingLocked.open()
        #expect(await rig.until { rig.results.count == 3 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 4, version: 7, outcome: .locked))
        #expect(press.verdicts.last == .locked && press.pressed == [2])
        rig.end()
    }

    /// The path's away (peer-to-peer Wi‑Fi, WAN, relayed) is the sound's only: it neither closes nor loosens the
    /// lease gate, and a menu press is stamped the same way, refused the same way once the lease ages out.
    @Test func m3_awayPath_neverTouchesTheInputLease() async throws {
        let rig = Rig("awayLease")
        rig.host.onMenuBarRequest = { request in DarkoMenuBarTree.answer(to: request, status: .noMenus) }
        try await rig.startAndOpen()
        let maxAge = try #require(rig.host.inputLeaseStatus?.maxAgeMs)
        rig.viewer.setAway(true)
        #expect(rig.viewer.isAway && rig.viewer.inputLeaseOpen)
        #expect(rig.host.inputLeaseStatus?.maxAgeMs == maxAge, "the age limit is the Host's link estimate alone")
        let invoke = try M3Menus.invoke(1, version: 1, appPID: 1)
        #expect(rig.viewer.sendMenuBarInvoke(invoke))
        rig.clock.advance(ms: UInt64(maxAge) + 1)
        #expect(!rig.viewer.sendMenuBarInvoke(invoke), "away or not, an aged-out lease refuses")
        #expect(rig.viewer.inputLeasePaused)
        rig.viewer.setAway(false)
        #expect(!rig.viewer.isAway && rig.viewer.inputLeasePaused, "home again doesn't reopen it either")
        rig.end()
    }

    // MARK: Menu bar: lock and replacement

    /// A lock while a handler works: its tree never goes (inline or bulk), only a status-only `locked` answer; the
    /// press handler's pre-press check says `locked`, so nothing is pressed. After the unlock a press against a tree
    /// shown before the lock is `changed` until a new tree is shown. A lock and unlock while a handler works still
    /// keep its tree back (`changed`). A tree already on its way to the engine queue when the Mac locks is dropped
    /// there, before its write. A replaced connection's handlers answer nothing, and their presses are `late`.
    @Test func m3_menuBar_lockOrReplacementSuppressesPendingTreesAndPresses() async throws {
        let rig = Rig("menuLock")
        let press = M3Press(rig, note: "Undo Typing")
        try await rig.startAndOpen()
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 1)))
        #expect(await rig.until { rig.trees.count == 1 })
        #expect(rig.trees.last?.status == .ok && rig.trees.last?.items.count == 3)

        // Held: the top level (inline), a 23 KiB menu (bulk) and a press, then the Mac locks.
        let locking = Gate()
        press.hold = locking
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 10)))
        #expect(rig.viewer.sendMenuBarRequest(try #require(DarkoMenuBarRequest(token: 11, version: 7, path: [3],
                                                                               title: "Format"))))
        #expect(rig.viewer.sendMenuBarInvoke(try press.choose(12)))
        #expect(await rig.until { locking.waiters == 3 })
        let inFlight = try #require(press.invokes.last)
        #expect(rig.host.canCommitMenuInvoke(inFlight) == nil)
        rig.host.screenLockChanged(true)
        #expect(rig.host.canCommitMenuInvoke(inFlight) == .locked)
        locking.open()
        #expect(await rig.until { rig.trees.count == 3 && rig.results.count == 1 })
        await rig.idle(0.2)
        #expect(rig.trees.dropFirst().map(\.token).sorted() == [10, 11])
        #expect(rig.trees.dropFirst().allSatisfy { $0.status == .locked && $0.items.isEmpty && $0.app.isEmpty })
        #expect(rig.results.last == DarkoMenuBarResult(token: 12, version: 7, outcome: .locked), "no note")
        #expect(press.pressed.isEmpty && press.verdicts == [.locked])
        #expect(rig.stream.bulkSent.isEmpty)

        // Unlocked: the tree shown before the lock no longer counts.
        rig.host.screenLockChanged(false)
        press.hold = nil
        #expect(rig.viewer.sendMenuBarInvoke(try press.choose(13)))
        #expect(await rig.until { rig.results.count == 2 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 13, version: 7, outcome: .changed))
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 14)))
        #expect(await rig.until { rig.trees.count == 4 })
        #expect(rig.trees.last?.status == .ok && rig.trees.last?.token == 14)
        #expect(rig.viewer.sendMenuBarInvoke(try press.choose(15)))
        #expect(await rig.until { rig.results.count == 3 })
        #expect(rig.results.last == DarkoMenuBarResult(token: 15, version: 7, outcome: .pressed, note: "Undo Typing"))
        #expect(press.pressed == [15])

        // Locked and unlocked again while a handler works: still never its tree.
        let relocking = Gate()
        press.hold = relocking
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 16)))
        #expect(await rig.until { relocking.waiters == 1 })
        rig.host.screenLockChanged(true)
        rig.host.screenLockChanged(false)
        relocking.open()
        #expect(await rig.until { rig.trees.count == 5 })
        #expect(rig.trees.last?.token == 16 && rig.trees.last?.status == .changed && rig.trees.last?.items.isEmpty == true)

        // A tree on its way to the engine queue when the Mac locks: dropped before its write.
        press.hold = nil
        let inlineBefore = rig.toViewer(DarkoMenuBarTree.sub)
        rig.queue.suspend()
        #expect(rig.host.pushMenuBarTop(M3Menus.top(token: 0, version: 8, appPID: 4242)))
        rig.host.screenLockChanged(true)
        rig.queue.resume()
        await rig.idle(0.2)
        #expect(rig.toViewer(DarkoMenuBarTree.sub) == inlineBefore && rig.trees.count == 5, "never written")
        rig.host.screenLockChanged(false)

        // Replaced while a press is in flight: its pre-press check is late, and nothing answers on the new one.
        #expect(rig.viewer.sendMenuBarRequest(.topLevel(token: 17)))
        #expect(await rig.until { rig.trees.count == 6 })
        #expect(rig.trees.last?.status == .ok)
        let replacing = try await press.hold(18)
        let replaced = try #require(press.invokes.last)
        rig.host.sessionEnded()
        let next = TestDarkoStream()
        rig.host.sessionBegan(darkoStream: next, peer: DarkoPeer())
        #expect(rig.host.canCommitMenuInvoke(replaced) == .late)
        replacing.open()
        #expect(await rig.until { press.verdicts.count == 3 })
        await rig.idle(0.1)
        #expect(press.verdicts.last == .late && press.pressed == [15] && rig.results.count == 3)
        #expect(next.bulkSent.isEmpty)
        rig.end()
    }

    // MARK: All Screens and a window's Aa: who may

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
            let rig = Rig(label, peer: peer, capturer: capturer)
            if hostSaysViewOnly { rig.host.isPeerViewOnly = { _ in true } }
            rig.host.captureTargetChanged(windowID: 42, sharedDisplayID: 1, virtualDisplayID: nil)
            var resizerAsked = 0
            rig.host.onWindowAaSet = { set in
                resizerAsked += 1
                return DarkoWindowAaState(seq: 0, windowID: set.windowID, status: .applied, appliedAaX100: 100,
                                          actualWidth: 1000, actualHeight: 700)
            }
            try await rig.startAndOpen()
            #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)))
            #expect(rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 2, windowID: 42, enabled: true, aaX100: 150,
                                                            paneWidth: 1000, paneHeight: 700)))
            #expect(await rig.until { !rig.overviewStates.isEmpty && rig.viewer.windowAaState != nil }, "\(label)")
            #expect(rig.overviewStates == [DarkoOverviewState(seq: 1, displayID: 0, status: .failed)], "\(label)")
            let aa = try #require(rig.viewer.windowAaState)
            #expect(aa.status == .refused && aa.seq == 2 && resizerAsked == 0, "\(label)")
            #expect(capturer.captureCount == 0, "\(label)")
            rig.end()
        }

        // A session sharing one window: no snapshots of every screen; sharing a display again, they go.
        let capturer = FakeCapturer(displays: [1, 2], imageBytes: 1_000)
        let rig = Rig("singleWindow", capturer: capturer)
        rig.host.captureTargetChanged(windowID: 42, sharedDisplayID: 1, virtualDisplayID: nil)
        try await rig.startAndOpen()
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 3)))
        #expect(await rig.until { !rig.overviewStates.isEmpty })
        #expect(rig.overviewStates == [DarkoOverviewState(seq: 3, displayID: 0, status: .failed)])
        #expect(capturer.captureCount == 0)
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 1, virtualDisplayID: nil)
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 4)))
        #expect(await rig.until { rig.thumbs.count == 2 })
        #expect(rig.thumbs.allSatisfy { $0.seq == 4 } && capturer.captureCount > 0)
        rig.end()
    }

    // MARK: The bulk pacer

    /// A newer snapshot of a screen replaces, in place, one that has not started; one being sent goes on; a cancelled
    /// request's never go; and nothing after `close()`. However fast a peer asks, one being sent and one waiting per
    /// screen is all that is held.
    @Test func bulkPacer_aNewerSnapshotReplacesTheOneWaiting() async throws {
        func chunks(_ seq: UInt16, display: UInt32, bytes: Int = 20_000) throws -> [OverviewThumbChunk] {
            try #require(OverviewThumbChunk.chunks(of: FakeCapturer.image(displayID: display, bytes: bytes), seq: seq,
                                                   displayID: display, width: 64, height: 64, format: .jpeg,
                                                   capturedAtUS: 1))
        }
        let stream = TestDarkoStream()
        let pacer = DarkoStreamBulkPacer(interval: 0.02, send: { stream.sendDarkoBulkStream($0) })
        func sent() -> [UInt16] { stream.thumbChunks.map(\.seq) }
        func waitForSent(_ count: Int) async {
            for _ in 0 ..< 500 where sent().count < count { try? await Task.sleep(for: .milliseconds(5)) }
        }
        pacer.enqueue(try chunks(1, display: 1))
        await waitForSent(1)
        // The first has started: a flood of newer ones of that screen leaves only the last waiting behind it.
        for seq in UInt16(2) ... 30 { pacer.enqueue(try chunks(seq, display: 1)) }
        pacer.enqueue(try chunks(40, display: 2))
        pacer.enqueue(try chunks(41, display: 3))
        pacer.enqueue(try chunks(42, display: 2))
        pacer.cancel(seq: 41)
        await waitForSent(9)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(sent() == [1, 1, 1, 30, 30, 30, 42, 42, 42])

        pacer.enqueue(try chunks(50, display: 1, bytes: 400_000))
        await waitForSent(10)
        pacer.close()
        pacer.enqueue(try chunks(51, display: 2))
        try? await Task.sleep(for: .milliseconds(40))
        let atEnd = sent()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(sent() == atEnd && !atEnd.contains(51), "nothing after close")
    }

    // MARK: View Only before the lease gate

    /// A View Only peer's INPUT is refused before the lease gate tracks it: however many distinct buttons it
    /// presses, nothing is held.
    @Test func fable_inputLease_viewOnlyPeerIsRefusedBeforeTracking() async throws {
        let rig = Rig("held", peer: DarkoPeer(isViewOnly: true))
        rig.host.isPeerViewOnly = { _ in true }
        try await rig.startAndOpen()
        let n = 2_000
        for i in 0 ..< n {
            if i % 2 == 0 {
                rig.send(DarkoInputKind.buttonDown, x: 5, y: 5, a: 1, b: 1_000 + i)
            } else {
                rig.send(DarkoInputKind.keyDown, x: 100_000 + i)
            }
        }
        #expect(await rig.until(timeout: 60) { rig.refused >= n })
        #expect(rig.host.inputDropReasons == [.viewOnly: n] && rig.real.isEmpty)
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        #expect(rig.host.inputLeaseStatus?.heldKeys.isEmpty == true)
        rig.end()
    }

    /// The Host app switches the key to View Only mid-press: the held button is let go of at once, and from then on
    /// nothing is tracked.
    @Test func fable_inputLease_switchToViewOnlyMidPressReleases() async throws {
        let rig = Rig("midpress")
        try await rig.startAndOpen()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 9, y: 9, a: 1))
        try #require(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        rig.host.isPeerViewOnly = { _ in true }   // (or asked again at the next INPUT)
        #expect(await rig.until { rig.synthetic == [TestInput(kind: 3, x: 9, y: 9, a: 1, b: 0)] })
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        rig.send(DarkoInputKind.buttonDown, x: 9, y: 9, a: 1, b: 1)
        #expect(await rig.until { rig.host.inputDropReasons[.viewOnly] == 1 })
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true && rig.synthetic.count == 1)
        rig.end()
    }

    // MARK: Privacy Curtain

    /// `CURTAIN_SET` without the feature or a handler is `disabledOnHost` (the handler never asked); with both, the
    /// handler gets the set and the session's peer, its immediate answer goes with the set's `seq`, a nil answer waits
    /// for `sendCurtainState`, and the curtain's last state goes again (seq 0) after the next `EXT_HELLO`, unless
    /// `onFeaturesNegotiated` sent one.
    @Test func m3_curtain_gatingEchoAndPush() async throws {
        // No handler: disabledOnHost after EXT_HELLO, and as the answer.
        do {
            let rig = Rig("curtainNoHandler")
            try await rig.startAndOpen()
            #expect(await rig.until { rig.curtainStates.count == 1 })
            #expect(rig.curtainStates == [DarkoCurtainState(seq: 0, active: false, status: .disabledOnHost)])
            #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 5, enabled: true)))
            #expect(await rig.until { rig.curtainStates.count == 2 })
            #expect(rig.curtainStates.last == DarkoCurtainState(seq: 5, active: false, status: .disabledOnHost))
            #expect(rig.viewer.curtainState == rig.curtainStates.last)
            rig.end()
        }

        // The feature off on the Host: a handler, never asked; the Viewer refuses to send; a raw one is refused.
        do {
            var options = Rig.options
            options.features.remove(.privacyCurtain)
            let rig = Rig("curtainOff", options: options)
            var asked = 0
            rig.host.onCurtainSet = { _, _ in
                asked += 1
                return DarkoCurtainState(active: true, status: .active)
            }
            try await rig.startAndOpen()
            #expect(!rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 1, enabled: true)))
            rig.sendRaw(.curtainSet(DarkoCurtainSet(seq: 2, enabled: true)))
            #expect(await rig.until { rig.curtainStates.count == 1 })
            #expect(rig.curtainStates == [DarkoCurtainState(seq: 2, active: false, status: .disabledOnHost)])
            #expect(asked == 0)
            rig.end()
        }

        // With a handler: the stored state after EXT_HELLO, the immediate echo, the later push.
        let peer = DarkoPeer(fingerprint: "ab:cd")
        let rig = Rig("curtain", peer: peer)
        var sets: [(set: DarkoCurtainSet, peer: DarkoPeer)] = []
        let answerLater = Flag(false)
        rig.host.onCurtainSet = { set, peer in
            sets.append((set, peer))
            // The policy's report carries no seq; the session sets it.
            return answerLater.value ? nil : DarkoCurtainState(seq: 999, active: false, status: .off, flags: [.locksOnLift])
        }
        let lifted = DarkoCurtainState(seq: 3, active: false, status: .liftPending, flags: [.locksOnLift], epoch: 4,
                                       screens: 2)
        rig.host.sendCurtainState(lifted)   // before any session's EXT_HELLO: kept
        #expect(rig.host.curtainState == lifted)
        try await rig.startAndOpen()
        #expect(await rig.until { rig.curtainStates.count == 1 })
        var unasked = lifted
        unasked.seq = 0
        #expect(rig.curtainStates == [unasked], "the curtain's last state, unasked, after EXT_HELLO")

        #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 7, enabled: true, hideLocalCursor: false)))
        #expect(await rig.until { rig.curtainStates.count == 2 })
        #expect(rig.curtainStates.last == DarkoCurtainState(seq: 7, active: false, status: .off, flags: [.locksOnLift]))
        #expect(sets.first?.set == DarkoCurtainSet(seq: 7, enabled: true, hideLocalCursor: false))
        #expect(sets.first?.peer == peer, "the session's peer, for the policy's peerAllowed")

        // Exclusion confirmed later: pushed.
        let up = DarkoCurtainState(seq: 7, active: true, status: .active, flags: [.cursorHidden], epoch: 5, screens: 2)
        rig.host.sendCurtainState(up)
        #expect(await rig.until { rig.curtainStates.count == 3 })
        #expect(rig.curtainStates.last == up && rig.viewer.curtainState == up)

        // A handler that answers later: nothing at once.
        answerLater.value = true
        #expect(rig.viewer.sendCurtainSet(DarkoCurtainSet(seq: 8, enabled: false)))
        #expect(await rig.until { sets.count == 2 })
        await rig.idle(0.1)
        #expect(rig.curtainStates.count == 3)
        let down = DarkoCurtainState(seq: 8, active: false, status: .off, epoch: 5)
        rig.host.sendCurtainState(down)
        #expect(await rig.until { rig.curtainStates.count == 4 })
        #expect(rig.curtainStates.last == down)
        #expect(rig.toViewer(DarkoCurtainState.sub) == 4)
        rig.end()

        // `onFeaturesNegotiated` sends a fresh state: the session sends no other.
        let fresh = Rig("curtainFresh")
        fresh.host.onCurtainSet = { set, _ in DarkoCurtainState(seq: set.seq, active: false, status: .off) }
        fresh.host.onFeaturesNegotiated = { [weak host = fresh.host] features, _ in
            guard features.contains(.privacyCurtain) else { return }
            host?.sendCurtainState(DarkoCurtainState(active: false, status: .noPermission))
        }
        try await fresh.startAndOpen()
        #expect(await fresh.until { fresh.curtainStates.count == 1 })
        await fresh.idle(0.1)
        #expect(fresh.curtainStates == [DarkoCurtainState(active: false, status: .noPermission)])
        #expect(fresh.toViewer(DarkoCurtainState.sub) == 1)
        fresh.end()
    }

    /// The Viewers' switch: a choice made in a session survives redials of the same Mac and is gone after a disconnect,
    /// on another Mac, or once someone at the Mac takes the curtain back; the saved setting raises it once a dial.
    @Test func m3_curtainControl_choiceAcrossRedials() async throws {
        let rig = Rig("curtainControl")
        rig.host.onCurtainSet = { set, _ in
            DarkoCurtainState(seq: set.seq, active: set.enabled, status: set.enabled ? .active : .off)
        }
        let control = PrivacyCurtainControl(session: rig.viewer)
        rig.viewer.onCurtainState = { control.stateArrived($0) }
        #expect(!control.isOffered && !control.set(true) && !control.isOn)
        try await rig.startAndOpen()

        let macA = String(repeating: "a", count: 64), macB = String(repeating: "b", count: 64)
        /// Whether a dial of `mac` asks for the curtain at its `EXT_HELLO`.
        func raises(on mac: String, savedDefault: Bool = false) -> Bool {
            control.dialWillStart(fingerprint: mac)
            control.extHelloArrived(fingerprint: mac, curtainOnConnect: savedDefault)
            return control.asked == true
        }

        // Trust on first use, the saved default off: stays off until the person raises it.
        control.dialWillStart(fingerprint: "")
        control.extHelloArrived(fingerprint: macA, curtainOnConnect: false)
        #expect(control.asked == nil && !control.isOn)
        #expect(control.set(true) && control.isOn)
        let up = await waitUntil(rig.pair) { control.asked == nil }
        #expect(up && control.isOn)
        // The Host lowers it by itself: off here too.
        rig.host.sendCurtainState(DarkoCurtainState(active: false, status: .off))
        let lowered = await waitUntil(rig.pair) { !control.isOn }
        #expect(lowered)

        control.dialEnded(redials: true)
        #expect(raises(on: macA), "the redial, pinned by now, keeps the choice")
        control.dialEnded(redials: true)
        control.dialWillStart(fingerprint: macA)
        control.extHelloArrived(fingerprint: macA, curtainOnConnect: false)
        let answered = await waitUntil(rig.pair) { control.asked == nil }
        #expect(answered)
        control.extHelloArrived(fingerprint: macA, curtainOnConnect: true)
        #expect(control.asked == nil, "once a dial")

        control.stateArrived(DarkoCurtainState(active: false, status: .takenBack))
        control.dialEnded(redials: true)
        #expect(!raises(on: macA, savedDefault: true), "taken back at the Mac: a redial never raises it again")

        control.dialEnded(redials: false)
        #expect(raises(on: macA, savedDefault: true), "a new Connect follows the saved setting")
        control.dialEnded(redials: true)
        #expect(!raises(on: macB), "a choice for one Mac is not another's")
        rig.end()
    }

    /// The Host answers a raise with `off` while it keeps the curtain out of its capture, and `active` once that holds:
    /// asked for until then, never up. A refusal, or `off` for a lift, settles it.
    @Test func m3_curtainControl_offIsNoAnswerToARaise() async throws {
        let rig = Rig("curtainPreparing")
        rig.host.onCurtainSet = { set, _ in DarkoCurtainState(seq: set.seq, active: false, status: .off) }
        let control = PrivacyCurtainControl(session: rig.viewer)
        rig.viewer.onCurtainState = { control.stateArrived($0) }
        try await rig.startAndOpen()

        #expect(control.set(true))
        #expect(await rig.until { rig.viewer.curtainState?.seq == 1 })
        #expect(control.asked == true && control.isOn && control.state?.active == false, "asked for, not up")
        rig.host.sendCurtainState(DarkoCurtainState(seq: 1, active: true, status: .active, screens: 1))
        #expect(await rig.until { control.asked == nil })
        #expect(control.isOn && control.state?.active == true)

        #expect(control.set(false))
        #expect(await rig.until { control.asked == nil })
        #expect(!control.isOn)

        #expect(control.set(true))
        rig.host.sendCurtainState(DarkoCurtainState(seq: 3, active: false, status: .unsupported))
        #expect(await rig.until { control.asked == nil })
        #expect(!control.isOn, "refused")
        rig.end()
    }

    /// Raised by the saved setting, the curtain follows that setting on a redial; the person's own choice outlasts it.
    @Test func m3_curtainControl_theSavedSettingIsNoChoice() async throws {
        let rig = Rig("curtainSetting")
        rig.host.onCurtainSet = { set, _ in
            DarkoCurtainState(seq: set.seq, active: set.enabled, status: set.enabled ? .active : .off)
        }
        let control = PrivacyCurtainControl(session: rig.viewer)
        rig.viewer.onCurtainState = { control.stateArrived($0) }
        try await rig.startAndOpen()
        let mac = String(repeating: "a", count: 64)
        func raises(savedSetting: Bool) -> Bool {
            control.dialWillStart(fingerprint: mac)
            control.extHelloArrived(fingerprint: mac, curtainOnConnect: savedSetting)
            defer { control.dialEnded(redials: true) }
            return control.asked == true
        }

        #expect(raises(savedSetting: true))
        #expect(!raises(savedSetting: false), "turned off in Mac Settings meanwhile")
        #expect(raises(savedSetting: true))
        #expect(control.set(false))
        #expect(!raises(savedSetting: true), "lowered by the person")
        rig.end()
    }

    // MARK: Paths and Picture in Picture

    /// USB is home for the sound; peer-to-peer Wi‑Fi (AWDL) is away, as WAN, ICE and relayed paths are.
    @Test func m3_isAwayPath_usbHomeAndPeerToPeerAway() {
        #expect(!DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .usb, isRemotePath: false)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .peerToPeer, isRemotePath: false)))
        #expect(!DarkoViewerSession.isAwayPath(.directUDP))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .udp, isRemotePath: true)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .ice, isRemotePath: false)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .usb, route: .relayed, isRemotePath: false)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .udp, route: .relayed, relayProtocol: .udp,
                                                             isRemotePath: false)))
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

        let queue = DispatchQueue(label: "test.engine.pip")
        let pair = queue.sync { DarkoPair(queue: queue, width: 64, height: 64, video: false) }
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(Array(playback.events.suffix(3)) == [.started(away: false), .muted(false),
                                                     .pictureInPicture(active: true, paused: true)])
        viewer.setPictureInPicture(active: false, paused: true)
        #expect(!viewer.pictureInPictureActive && !viewer.pictureInPicturePaused)
        #expect(playback.events.last == .pictureInPicture(active: false, paused: false))
        viewer.detach()
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(Array(playback.events.suffix(2)) == [.started(away: false), .muted(false)],
                "not active: nothing re-applied")
        #expect(!playback.events.contains { if case .foreground = $0 { true } else { false } })
        viewer.detach()
    }

    // MARK: Strict Lossless on a stock Host without a lossless keyframe

    /// A Strict Lossless dial without video to a stock Host that paints the screen exactly but never applies a lossless
    /// keyframe must not stay hidden (and keep input closed) for good. Past `strictKeyframeGraceSeconds` (3 s by
    /// default, shortened here) the picture shows.
    @Test func fable_strict_stockHostWithoutAKeyframeShowsAfterTheGrace() async {
        let queue = DispatchQueue(label: "test.engine.grace")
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
        #expect(queue.sync { pair.settle() })
        await drainMain()
        #expect(viewer.isBestEffortStrictLossless)
        #expect(await waitUntil(pair, timeout: 5) { !viewer.shouldHidePictureUntilExactKeyframe },
                "an exact picture must not stay hidden")
        #expect(queue.sync { pair.canvasMatchesFrame() }, "the Viewer's canvas is the Mac's screen, pixel for pixel")
        #expect(viewer.keyframeAppliedSinceHello || viewer.keyframeWaitTimedOut)
        #expect(!viewer.shouldBlockInput)
        viewer.detach()
        #expect(!viewer.keyframeWaitTimedOut, "reset with the connection")
    }

    /// The grace starts at each HELLO and is void once the session moves on: a detach before it ends leaves the
    /// next connection's picture hidden for its own keyframe.
    @Test func fable_strict_keyframeGraceIsPerConnection() async {
        let queue = DispatchQueue(label: "test.engine.grace2")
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
        #expect(await waitFor(timeout: 5) { !viewer.shouldHidePictureUntilExactKeyframe })
        #expect(viewer.keyframeWaitTimedOut, "its own grace still shows it, best effort")
        viewer.detach()
    }
}

/// What a handler reads as it stands then (main).
@MainActor
private final class Flag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

/// A Host app's menu handlers that answer at once, and what they were asked (main).
@MainActor
private final class M3Calls {
    var requests: [DarkoMenuBarRequest] = []
    var invokes: [DarkoMenuBarInvoke] = []
    /// What they answer (nil: an empty `ok` tree, a plain press).
    var tree: DarkoMenuBarTree?
    var result: DarkoMenuBarResult?

    func answer(_ rig: Rig) {
        rig.host.onMenuBarRequest = { request in
            self.requests.append(request)
            return self.tree ?? DarkoMenuBarTree.answer(to: request, status: .ok)
        }
        rig.host.onMenuBarInvoke = { invoke in
            self.invokes.append(invoke)
            return self.result ?? DarkoMenuBarResult(answering: invoke, outcome: .pressed)
        }
    }
}

/// The Host app's menu mirror and press handler as they really work (main): each waits on `hold`, if there is one, and
/// a press is made only on `canCommitMenuInvoke`'s word.
@MainActor
private final class M3Press {
    private let rig: Rig
    private let version: UInt32
    private let appPID: Int32
    var hold: Gate?
    private(set) var requests: [DarkoMenuBarRequest] = []
    private(set) var invokes: [DarkoMenuBarInvoke] = []
    private(set) var verdicts: [DarkoMenuOutcome?] = []
    private(set) var pressed: [UInt16] = []

    init(_ rig: Rig, version: UInt32 = 7, appPID: Int32 = 4242, note: String = "") {
        self.rig = rig
        self.version = version
        self.appPID = appPID
        rig.host.onMenuBarRequest = { request in
            self.requests.append(request)
            await self.hold?.wait()
            return request.isTopLevel ? M3Menus.top(token: 0, version: version, appPID: appPID)
                                      : M3Menus.bigMenu(token: 0, version: version, appPID: appPID)
        }
        rig.host.onMenuBarInvoke = { [weak host = rig.host] invoke in
            self.invokes.append(invoke)
            await self.hold?.wait()
            let verdict: DarkoMenuOutcome? = if let host { host.canCommitMenuInvoke(invoke) } else { .late }
            self.verdicts.append(verdict)
            if verdict == nil { self.pressed.append(invoke.token) }
            return DarkoMenuBarResult(answering: invoke, outcome: verdict ?? .pressed, note: note)
        }
    }

    func choose(_ token: UInt16) throws -> DarkoMenuBarInvoke {
        try M3Menus.invoke(token, version: version, appPID: appPID)
    }

    /// Presses, and holds the handler until the returned gate opens.
    func hold(_ token: UInt16) async throws -> Gate {
        let gate = Gate()
        hold = gate
        #expect(rig.viewer.sendMenuBarInvoke(try choose(token)))
        #expect(await rig.until { gate.waiters == 1 })
        return gate
    }

    /// After a blackout: fresh leases and the checkpoint reopen the gate.
    func reopenLease() async throws {
        for _ in 0 ..< 4 where !rig.viewer.inputLeaseOpen {
            rig.heartbeat()
            _ = await rig.until(timeout: 0.3) { self.rig.viewer.inputLeaseOpen }
        }
        try #require(await rig.until { self.rig.isOpen })
    }
}

private enum M3Menus {
    static func invoke(_ token: UInt16, version: UInt32, appPID: Int32) throws -> DarkoMenuBarInvoke {
        try #require(DarkoMenuBarInvoke(token: token, version: version, appPID: appPID, path: [1, 2], title: "New"))
    }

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
