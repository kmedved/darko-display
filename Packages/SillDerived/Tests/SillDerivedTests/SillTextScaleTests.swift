// SPDX-License-Identifier: Apache-2.0
// Checks the Aa rules derived from Sill's Sources/StreamProtocol/TextScale.swift and the ruler's
// arithmetic from iOSClient/StreamScreen.swift's TextScaleControl (Sill at 16a7d44, Copyright 2026
// Noah Saffer).

import CoreGraphics
import SillTextScale
import SillTextScaleUI
import Testing

@Suite("Aa detents")
struct TextScaleDetentTests {
    @Test("0.5× to 1.5× in 0.25 steps, and Off below them only when offered")
    func detents() {
        #expect(TextScale.scales == [0.5, 0.75, 1.0, 1.25, 1.5])
        #expect(TextScale.detents(offered: false) == [0.5, 0.75, 1.0, 1.25, 1.5])
        #expect(TextScale.detents(offered: true) == [0.25, 0.5, 0.75, 1.0, 1.25, 1.5])
        #expect(TextScale.off == 0.25)
    }

    @Test("stepping walks the detents and stops at the ends")
    func stepping() {
        #expect(TextScale.step(from: 1.0, up: true, offered: false) == 1.25)
        #expect(TextScale.step(from: 1.0, up: false, offered: false) == 0.75)
        #expect(TextScale.step(from: 1.5, up: true, offered: false) == 1.5)
        #expect(TextScale.step(from: 0.5, up: false, offered: false) == 0.5)
        // With Off offered, below 0.5× is Off; without it, 0.5× is the end.
        #expect(TextScale.step(from: 0.5, up: false, offered: true) == TextScale.off)
        #expect(TextScale.step(from: TextScale.off, up: false, offered: true) == TextScale.off)
        #expect(TextScale.step(from: TextScale.off, up: true, offered: true) == 0.5)
        // Off where it is not offered, or a value off the ruler, steps from 1×.
        #expect(TextScale.step(from: TextScale.off, up: true, offered: false) == 1.25)
        #expect(TextScale.step(from: 0.6, up: false, offered: false) == 0.75)
    }

    @Test("a full walk up and down visits every detent once")
    func walk() {
        var position = 0.5
        var visited = [position]
        while true {
            let next = TextScale.step(from: position, up: true, offered: false)
            if next == position { break }
            visited.append(next)
            position = next
        }
        #expect(visited == TextScale.scales)
    }

    @Test("snapping clamps to the ends and picks the nearest detent")
    func snapping() {
        #expect(TextScale.snap(2.0, offered: false) == 1.5)
        #expect(TextScale.snap(-1, offered: false) == 0.5)
        #expect(TextScale.snap(0.1, offered: false) == 0.5)
        #expect(TextScale.snap(0.1, offered: true) == TextScale.off)
        #expect(TextScale.snap(0.3, offered: true) == TextScale.off)
        #expect(TextScale.snap(0.3, offered: false) == 0.5)
        #expect(TextScale.snap(0.86, offered: false) == 0.75)
        #expect(TextScale.snap(0.9, offered: false) == 1.0)
        #expect(TextScale.snap(1.3, offered: false) == 1.25)
    }

    @Test("where a scale sits, and the scale a detent stands for")
    func positions() {
        #expect(TextScale.position(of: nil, offered: false) == 1.0)
        #expect(TextScale.position(of: nil, offered: true) == TextScale.off)
        #expect(TextScale.position(of: 1.25, offered: false) == 1.25)
        #expect(TextScale.scale(at: TextScale.off) == nil)
        #expect(TextScale.scale(at: 0.75) == 0.75)
        #expect(TextScale.endsFit(from: 1.0, to: nil))
        #expect(!TextScale.endsFit(from: nil, to: nil))
        #expect(!TextScale.endsFit(from: 1.0, to: 1.25))
    }
}

@Suite("Aa labels")
struct TextScaleLabelTests {
    @Test("titles", arguments: [
        (0.25, "Off"), (0.5, "0.5×"), (0.75, "0.75×"), (1.0, "1×"), (1.25, "1.25×"), (1.5, "1.5×"),
    ])
    func title(position: Double, title: String) {
        #expect(TextScale.title(at: position) == title)
    }

    @Test("what VoiceOver speaks", arguments: [
        (0.25, "Off"), (0.5, "0.5 times"), (0.75, "0.75 times"), (1.0, "1 times"), (1.25, "1.25 times"), (1.5, "1.5 times"),
    ])
    func spoken(position: Double, spoken: String) {
        #expect(TextScale.spoken(at: position) == spoken)
    }

    @Test("numbers drop trailing zeros")
    func numbers() {
        #expect(TextScale.number(1.0) == "1")
        #expect(TextScale.number(0.5) == "0.5")
        #expect(TextScale.number(1.25) == "1.25")
        #expect(TextScale.number(1.5) == "1.5")
    }
}

@Suite("Aa gating")
struct TextScaleGatingTests {
    @Test("Off is not offered on the virtual display, where no scale is 1×")
    func offersOff() {
        #expect(!TextScale.offersOff(virtualDisplay: true))
        #expect(TextScale.offersOff(virtualDisplay: false))
        #expect(TextScale.offersOff(virtualDisplay: nil))      // before the Mac says
    }

    @Test("while a window streams, where it streams decides")
    func offersOffForAWindow() {
        // Virtual Display on, but the window streams in place: Off is back.
        #expect(TextScale.offersOff(virtualDisplay: true, streamingWindow: true, onVirtualDisplay: false))
        // Staged on the virtual display after the setting went off: still 1×.
        #expect(!TextScale.offersOff(virtualDisplay: false, streamingWindow: true, onVirtualDisplay: true))
        // The Mac has not said where: the setting decides.
        #expect(!TextScale.offersOff(virtualDisplay: true, streamingWindow: true, onVirtualDisplay: nil))
        // Nothing or the Desktop streams: the running stream's word counts for nothing.
        #expect(!TextScale.offersOff(virtualDisplay: true, streamingWindow: false, onVirtualDisplay: false))
    }

    @Test("Aa can be used only while what streams is sized by it")
    func selectable() {
        #expect(TextScale.selectable(sized: true))
        #expect(!TextScale.selectable(sized: false))
        #expect(TextScale.unavailableHint == "Available for a window.")
    }

    @Test("a release sets the scale only when Aa can be used and the value moved")
    func release() {
        #expect(TextScaleRuler.commits(live: 1.25, position: 1.0, available: true))
        #expect(!TextScaleRuler.commits(live: 1.0, position: 1.0, available: true))     // a plain tap
        #expect(!TextScaleRuler.commits(live: 1.25, position: 1.0, available: false))   // dimmed
    }
}

@Suite("Aa ruler")
struct TextScaleRulerTests {
    @Test("two detents show each side of the thumb")
    func width() {
        #expect(TextScaleRuler.width(pointsPerStep: 44) == 236)
        #expect(TextScaleRuler.width(pointsPerStep: 36) == 204)
    }

    @Test("the drag moves one detent per step's travel, clamped")
    func drag() {
        #expect(TextScaleRuler.detent(from: 1.0, drag: 44, pointsPerStep: 44, offered: false) == 1.25)
        #expect(TextScaleRuler.detent(from: 1.0, drag: 20, pointsPerStep: 44, offered: false) == 1.0)
        #expect(TextScaleRuler.detent(from: 1.0, drag: 23, pointsPerStep: 44, offered: false) == 1.25)
        #expect(TextScaleRuler.detent(from: 1.0, drag: -88, pointsPerStep: 44, offered: false) == 0.5)
        #expect(TextScaleRuler.detent(from: 1.0, drag: 1000, pointsPerStep: 44, offered: false) == 1.5)
        #expect(TextScaleRuler.detent(from: 1.0, drag: -1000, pointsPerStep: 44, offered: false) == 0.5)
        #expect(TextScaleRuler.detent(from: 1.0, drag: -1000, pointsPerStep: 44, offered: true) == TextScale.off)
    }

    @Test("the ticks slide under the fixed thumb")
    func ticks() {
        #expect(TextScaleRuler.tickX(1.0, live: 1.0, midX: 118, pointsPerStep: 44) == 118)
        #expect(TextScaleRuler.tickX(1.5, live: 1.0, midX: 118, pointsPerStep: 44) == 206)
        #expect(TextScaleRuler.tickX(0.5, live: 1.0, midX: 118, pointsPerStep: 44) == 30)
    }
}
