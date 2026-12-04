// DarkoAudio tests — Picture in Picture and the Mac's sound: when it is heard, and when the app's audio
// session is held for AVKit.
//
// Copyright 2026 darko-display contributors. Licensed under the Apache License, Version 2.0 (see LICENSE).
// Written for darko-display (no Sill code): the rules checked are PictureInPictureAudio.swift's, whose
// `heard` and session hold are derived from Sill's (see that file and NOTICE).

import DarkoAudioPlayout
import Foundation
import Testing

@Suite("Picture in Picture: the sound heard")
struct PictureInPictureHeardTests {
    @Test("heard = (app ∧ scene in the foreground) ∨ (PiP active ∧ not paused): all 16 rows")
    func truthTable() {
        for app in [false, true] {
            for scene in [false, true] {
                for active in [false, true] {
                    for paused in [false, true] {
                        let expected = (app && scene) || (active && !paused)
                        #expect(PictureInPictureAudio.heard(appForeground: app, sceneForeground: scene,
                                                            pipActive: active, pipPaused: paused) == expected,
                                "app \(app) scene \(scene) active \(active) paused \(paused)")
                    }
                }
            }
        }
        // The rows that matter, by name.
        #expect(PictureInPictureAudio.heard(appForeground: false, sceneForeground: false, pipActive: true, pipPaused: false))
        #expect(!PictureInPictureAudio.heard(appForeground: false, sceneForeground: false, pipActive: true, pipPaused: true))
        #expect(!PictureInPictureAudio.heard(appForeground: true, sceneForeground: false, pipActive: false, pipPaused: false))
        #expect(PictureInPictureAudio.heard(appForeground: true, sceneForeground: true, pipActive: true, pipPaused: true))
    }

    @Test("App Lock locked: never heard, in front or in Picture in Picture playing (all 16 rows); open: as before")
    func appLockedSilences() {
        for app in [false, true] {
            for scene in [false, true] {
                for active in [false, true] {
                    for paused in [false, true] {
                        #expect(!PictureInPictureAudio.heard(appForeground: app, sceneForeground: scene, pipActive: active,
                                                             pipPaused: paused, appLocked: true),
                                "app \(app) scene \(scene) active \(active) paused \(paused)")
                        #expect(PictureInPictureAudio.heard(appForeground: app, sceneForeground: scene, pipActive: active,
                                                            pipPaused: paused, appLocked: false)
                                == PictureInPictureAudio.heard(appForeground: app, sceneForeground: scene, pipActive: active,
                                                               pipPaused: paused))
                    }
                }
            }
        }
    }

    @Test("AudioOutput under App Lock: silent at once in front and with Picture in Picture playing; heard again when it opens")
    func outputAppLocked() {
        let output = AudioOutput()
        #expect(output.isHeard)
        output.setAppLocked(true)                                       // Lock Now, in front
        #expect(!output.isHeard)
        output.setSceneForeground(false)
        output.setPictureInPicture(active: true, paused: false)         // a lock or lease while PiP plays
        #expect(!output.isHeard)
        output.setAppLocked(true)                                       // again: nothing new
        #expect(!output.isHeard)
        output.setAppLocked(false)
        #expect(output.isHeard, "open again: Picture in Picture playing is heard")
        output.setPictureInPicture(active: false, paused: false)
        #expect(!output.isHeard)
        output.setSceneForeground(true)
        #expect(output.isHeard)
        output.setAppLocked(true)
        output.setMuted(false)                                          // unmuting under the lock hears nothing
        #expect(!output.isHeard)
    }

    @Test("AudioOutput follows it: the scene away, Picture in Picture playing, then paused")
    func outputFollows() {
        let output = AudioOutput()
        #expect(output.isHeard)
        output.setSceneForeground(false)
        #expect(!output.isHeard)
        output.setPictureInPicture(active: true, paused: false)
        #expect(output.isHeard)
        output.setPictureInPicture(active: true, paused: true)
        #expect(!output.isHeard)
        output.setPictureInPicture(active: true, paused: false)
        #expect(output.isHeard)
        output.setPictureInPicture(active: false, paused: false)
        #expect(!output.isHeard)
        output.setSceneForeground(true)
        #expect(output.isHeard)
        output.setPictureInPicture(active: true, paused: true)          // in front, paused there: still heard
        #expect(output.isHeard)
    }
}

@Suite("Picture in Picture: the audio session's hold")
struct PictureInPictureHoldTests {
    @Test("Offered in the foreground: held; left: kept 1 s for AVKit, then let go")
    func offeredThenLeft() {
        var h = PictureInPictureHold()
        #expect(!h.wants(at: 0) && !h.held)
        #expect(h.setOffered(true, at: 10) == true)
        #expect(h.setOffered(true, at: 11) == nil)                      // nothing new
        #expect(h.setForegroundActive(false, at: 20) == nil)            // the settle starts: still held
        #expect(h.settleEnds == 21)
        #expect(h.tick(at: 20.99) == nil)
        #expect(h.tick(at: 21) == false)                               // Picture in Picture did not start
        #expect(!h.held && h.settleEnds == nil)
        #expect(h.setForegroundActive(true, at: 30) == true)           // back, still offered
    }

    @Test("Picture in Picture starts within the settle: held while active, paused or not; didStop lets go")
    func startedThenStopped() {
        var h = PictureInPictureHold()
        _ = h.setOffered(true, at: 0)
        _ = h.setForegroundActive(false, at: 5)
        #expect(h.setPictureInPicture(active: true, at: 5.4) == nil)    // held already
        #expect(h.settleEnds == nil)
        #expect(h.tick(at: 100) == nil)                                 // past the settle: PiP keeps it
        #expect(h.held)
        #expect(h.setPictureInPicture(active: false, at: 200) == false)
        #expect(!h.held)
    }

    @Test("Back in front: PiP stops, the offer holds it on")
    func backInFront() {
        var h = PictureInPictureHold()
        _ = h.setOffered(true, at: 0)
        _ = h.setForegroundActive(false, at: 5)
        _ = h.setPictureInPicture(active: true, at: 5.2)
        #expect(h.setForegroundActive(true, at: 50) == nil)
        #expect(h.setPictureInPicture(active: false, at: 50.1) == nil)
        #expect(h.held)
    }

    @Test("Not offered: never held, but PiP showing holds it")
    func notOffered() {
        var h = PictureInPictureHold()
        #expect(h.setForegroundActive(false, at: 1) == nil)
        #expect(h.setForegroundActive(true, at: 2) == nil)
        #expect(!h.held)
        #expect(h.setPictureInPicture(active: true, at: 3) == true)
        #expect(h.setPictureInPicture(active: false, at: 4) == false)
    }

    @Test("The session's end and an App Lock lock let go at once, even mid-PiP or mid-settle")
    func endings() {
        var playing = PictureInPictureHold()
        _ = playing.setOffered(true, at: 0)
        _ = playing.setForegroundActive(false, at: 1)
        _ = playing.setPictureInPicture(active: true, at: 1.3)
        #expect(playing.end(at: 40) == false)
        #expect(!playing.held && !playing.offered && !playing.pipActive)
        #expect(playing.tick(at: 41) == nil)

        var settling = PictureInPictureHold()
        _ = settling.setOffered(true, at: 0)
        _ = settling.setForegroundActive(false, at: 1)
        #expect(settling.end(at: 1.5) == false)
        #expect(settling.settleEnds == nil)

        var idle = PictureInPictureHold()
        #expect(idle.end(at: 0) == nil)                                 // nothing held: nothing to do
        // Withdrawn offer in the foreground (App Lock locked: no longer offered).
        var withdrawn = PictureInPictureHold()
        _ = withdrawn.setOffered(true, at: 0)
        #expect(withdrawn.setOffered(false, at: 2) == false)
    }

    @Test("Started outside the foreground: no settle, the hold waits for an offer in front")
    func startsInBackground() {
        var h = PictureInPictureHold(foregroundActive: false)
        #expect(h.setOffered(true, at: 0) == nil)
        #expect(h.setForegroundActive(true, at: 1) == true)
    }
}

/// Stands in for AVAudioSession: counts takes and gives, answers as told.
final class SessionStandIn: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [Bool] = []
    private var _takes = true
    var calls: [Bool] { lock.withLock { _calls } }
    func refuseTakes(_ refuse: Bool) { lock.withLock { _takes = !refuse } }
    func hold(_ want: Bool) -> Bool {
        lock.withLock {
            _calls.append(want)
            return want ? _takes : false
        }
    }
}

@Suite("Picture in Picture: the session hold's calls")
struct PictureInPictureSessionHoldTests {
    @Test("Balanced: a take while held and a give while not are nothing")
    func balanced() {
        let session = SessionStandIn()
        let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
        #expect(hold.set(true))
        #expect(hold.set(true))
        #expect(!hold.set(false))
        #expect(!hold.set(false))
        #expect(session.calls == [true, false])
        #expect(!hold.isHeld)
    }

    @Test("A take refused (a call has the session) holds nothing: no give follows, the next ask tries again")
    func refusedTake() {
        let session = SessionStandIn()
        let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
        session.refuseTakes(true)
        #expect(!hold.set(true))
        #expect(!hold.set(false))
        #expect(session.calls == [true])
        session.refuseTakes(false)
        #expect(hold.set(true))
        #expect(session.calls == [true, true])
    }

    @Test("Requests run in order on the hold's queue")
    func ordered() {
        let session = SessionStandIn()
        let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
        for want in [true, false, true, true, false] { hold.request(want) }
        hold.flush()
        #expect(session.calls == [true, false, true, false])
        #expect(!hold.isHeld)
    }

    @Test("A hold that goes while held gives the session back")
    func givenBackOnRelease() {
        let session = SessionStandIn()
        do {
            let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
            hold.set(true)
        }
        #expect(session.calls == [true, false])
    }

    @Test("A media services reset: a held session is given back and taken again; one not held is left alone")
    func mediaServicesReset() {
        let session = SessionStandIn()
        let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
        #expect(!hold.retake())
        #expect(session.calls.isEmpty, "not held: nothing to take again")
        hold.set(true)
        #expect(hold.retake() && hold.isHeld)
        #expect(session.calls == [true, false, true])
        // Queued in order with the requests.
        hold.request(false)
        hold.mediaServicesWereReset()
        hold.request(true)
        hold.mediaServicesWereReset()
        hold.flush()
        #expect(session.calls == [true, false, true, false, true, false, true])
        #expect(hold.isHeld)
    }

    @Test("A take refused after a reset holds nothing: no give follows, the next ask tries again")
    func resetTakeRefused() {
        let session = SessionStandIn()
        let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
        hold.set(true)
        session.refuseTakes(true)
        #expect(!hold.retake() && !hold.isHeld)
        #expect(!hold.set(false))
        #expect(session.calls == [true, false, true])
        session.refuseTakes(false)
        #expect(hold.set(true))
    }

    @Test("The rule drives the hold: offered, away, PiP, stopped")
    func ruleDrivesHold() {
        let session = SessionStandIn()
        let hold = PictureInPictureSessionHold(hold: { session.hold($0) })
        var rule = PictureInPictureHold()
        let events: [Bool?] = [
            rule.setOffered(true, at: 0),
            rule.setForegroundActive(false, at: 10),
            rule.setPictureInPicture(active: true, at: 10.5),
            rule.tick(at: 12),
            rule.setPictureInPicture(active: false, at: 60),
        ]
        for change in events.compactMap({ $0 }) { hold.request(change) }
        hold.flush()
        #expect(session.calls == [true, false])
    }
}
