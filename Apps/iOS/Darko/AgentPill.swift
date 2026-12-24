// darko-display (MIT). An agent is driving the Mac: one tap stops it (`AGENT_CONTROL`), over every layout's picture. It
// never fades: what it says is so now.
import DarkoCore
import DuoDerived
import SwiftUI

struct AgentPill: View {
    let model: SessionModel

    var body: some View {
        if let status = model.agentStatus, status.active {
            if status.paused {
                paused(status)
            } else if status.canStop {
                stop(status)
            }
        }
    }

    private func stop(_ status: DarkoAgentStatus) -> some View {
        Button { model.controlAgent(.pause) } label: {
            Label("Stop Agent", systemImage: "stop.fill")
                .font(.callout.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: KeyLook.minTouch)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(.red), in: .capsule)
        .accessibilityHint(status.label.isEmpty ? "An agent is using the Mac." : "“\(status.label)” is using the Mac.")
        .accessibilityIdentifier("darko.stopAgent")
        .darkoProbe("darko.stopAgent")
    }

    private func paused(_ status: DarkoAgentStatus) -> some View {
        HStack(spacing: 4) {
            Label("Agent Paused", systemImage: "pause.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
            if status.canStop {
                Button("Resume") { model.controlAgent(.resume) }
                    .font(.callout.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .frame(minWidth: 64, minHeight: KeyLook.minTouch)
                    .contentShape(.rect)
                    .accessibilityIdentifier("darko.resumeAgent")
                    .darkoProbe("darko.resumeAgent")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, status.canStop ? 10 : 16)
        .frame(minHeight: KeyLook.minTouch)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.agentPaused")
        .darkoProbe("darko.agentPaused")
    }
}
