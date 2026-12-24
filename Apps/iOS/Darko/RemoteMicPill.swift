// darko-display (MIT). This device as the Mac's microphone, over every layout's picture: Stop Mic while it is on, or
// "Your Mac is listening" while an app there waits for it. Under Stop Agent, and never like it: orange, with dark words
// and the microphone.
import DarkoCore
import DuoDerived
import SwiftUI
import UIKit

/// What lies over the picture's top: an agent to stop, the microphone.
struct PicturePills: View {
    let model: SessionModel

    var body: some View {
        VStack(spacing: 8) {
            AgentPill(model: model)
            RemoteMicPill(model: model)
        }
        .animation(.smooth, value: model.remoteMic.isOn)
        .animation(.smooth, value: model.remoteMic.asks)
    }
}

struct RemoteMicPill: View {
    let model: SessionModel

    private var mic: RemoteMicEngine { model.remoteMic }

    var body: some View {
        if mic.isOn {
            stop
        } else if mic.asks {
            asks
        }
    }

    private var stop: some View {
        Button { mic.stop() } label: {
            Label("Stop Mic", systemImage: mic.state == .live ? "mic.fill" : "mic")
                .font(.callout.weight(.bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .frame(minHeight: KeyLook.minTouch)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(.orange), in: .capsule)
        .accessibilityHint(mic.state == .live ? "“\(model.sessionName)” hears this \(Self.device)."
            : "Waiting for the Mac.")
        .accessibilityIdentifier("darko.stopMic")
        .darkoProbe("darko.stopMic")
    }

    /// In a line where it fits, else the buttons under the words.
    private var asks: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                listening
                use
                dismiss
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            VStack(spacing: 0) {
                listening.padding(.top, 12)
                HStack(spacing: 4) {
                    use
                    dismiss
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(minHeight: KeyLook.minTouch)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.macListeningBanner")
        .darkoProbe("darko.macListeningBanner")
    }

    private var listening: some View {
        Label("Your Mac is listening", systemImage: "waveform")
            .font(.callout)
            .lineLimit(1)
            .fixedSize()
    }

    private var use: some View {
        Button { mic.start() } label: {
            Text("Use \(Self.device) Mic")
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.orange, in: .capsule)
                .frame(minHeight: KeyLook.minTouch)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("darko.useMic")
        .darkoProbe("darko.useMic")
    }

    private var dismiss: some View {
        Button("Not Now", systemImage: "xmark") { mic.dismissAsk() }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: KeyLook.minTouch, height: KeyLook.minTouch)
            .contentShape(.rect)
            .accessibilityIdentifier("darko.macListeningBanner.dismiss")
            .darkoProbe("darko.macListeningBanner.dismiss")
    }

    /// "iPhone" or "iPad".
    static let device = UIDevice.current.model
}

/// Use as Mac Mic, or Stop Mac Mic: beside the picture where there's no trackpad deck to hold, and in the Connection
/// sheet.
struct RemoteMicButton: View {
    let model: SessionModel

    var body: some View {
        let on = model.remoteMic.isOn
        Button(on ? "Stop Mac Mic" : "Use as Mac Mic", systemImage: on ? "mic.fill" : "mic.badge.plus") {
            if on { model.remoteMic.stop() } else { model.remoteMic.start() }
        }
        .foregroundStyle(on ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
        .accessibilityHint(on ? "" : "Apps on the Mac hear this \(RemoteMicPill.device).")
        .accessibilityIdentifier("darko.macMic")
    }
}
