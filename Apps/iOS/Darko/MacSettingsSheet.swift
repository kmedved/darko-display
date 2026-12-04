// darko-display (MIT). One saved Mac's settings (extras blueprint §2.5; transport blueprint §3.5): Unlock
// Automatically (`AutoUnlockSection`), and whether this Mac is reached through the Zero-VPN relay when no direct
// address answers, optionally through its own signaling server (`HostRecordV1.relay`, synced with the record). Opened
// from My Hosts' context menu ("Settings…") and from the session's Connection info.
// M3: "Curtain this Mac's screen while I'm connected" (`HostRecordV1.curtainOnConnect`, synced with the record): the
// Privacy Curtain goes up as this device connects, when the Host offers it.
import DarkoRelay
import DarkoSync
import DuoDerived
import GlassActTransport
import SwiftUI

struct MacSettingsSheet: View {
    let model: SessionModel
    let record: HostRecordV1
    @Environment(\.dismiss) private var dismiss
    @State private var relayOn: Bool
    @State private var relayURL: String
    @State private var urlProblem: String?
    @State private var curtainOnConnect: Bool

    init(model: SessionModel, record: HostRecordV1) {
        self.model = model
        self.record = record
        _relayOn = State(initialValue: record.relay?.enabled != false)
        _relayURL = State(initialValue: record.relay?.url ?? "")
        _curtainOnConnect = State(initialValue: record.curtainOnConnect == true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Key") {
                        Text(QUICIdentity.abbreviatedKeyString(record.fp))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                    ForEach(record.addrs, id: \.pinKey) { address in
                        LabeledContent(DirectoryDial.kindTitle(address.kind),
                                       value: address.port == 4433 ? address.host : "\(address.host):\(address.port)")
                    }
                }
                AutoUnlockSection(fingerprint: record.fp, hostName: record.name, vault: model.vault,
                                  defaults: model.settingsDefaults, appLockOn: model.appLockOn(),
                                  appLocked: model.locked, changed: { model.autoUnlockSettingChanged() })
                Section {
                    Toggle("Curtain this Mac’s screen while I’m connected", isOn: Binding(get: { curtainOnConnect },
                                                                                       set: { on in
                        curtainOnConnect = on
                        model.directory.setCurtainOnConnect(for: record.fp, on)
                    }))
                    .accessibilityIdentifier("darko.macCurtainToggle")
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("People at the Mac see a dark screen instead of what you’re doing. A key or click there locks the Mac; the curtain lifts shortly after you disconnect. The Mac must allow the Privacy Curtain in Darko Host.")
                }
                Section {
                    Toggle("Use the Zero-VPN Relay", isOn: Binding(get: { relayOn }, set: { on in
                        relayOn = on
                        saveRelay()
                    }))
                    .disabled(!model.relayEnabledOnDevice)
                    .accessibilityIdentifier("darko.macRelayToggle")
                    TextField("Signaling server (optional)", text: $relayURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(saveRelay)
                        .disabled(!relayOn || !model.relayEnabledOnDevice)
                    if let urlProblem {
                        Text(urlProblem).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("Away from Home")
                } footer: {
                    Text(model.relayEnabledOnDevice
                         ? "When none of this Mac’s addresses answers, Darko reaches it over the internet: peer to peer when it can, through an encrypted relay otherwise. The server only introduces the two; it never sees the picture."
                         : "Turn on the Zero-VPN Relay in Darko’s Settings to use it.")
                }
            }
            .navigationTitle(record.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveRelay()
                        dismiss()
                    }
                }
            }
        }
        .accessibilityIdentifier("darko.macSettings")
    }

    private func saveRelay() {
        let text = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, RelayDefaults.normalizedBaseURL(text) == nil {
            urlProblem = "Enter a wss:// or https:// address."
            return
        }
        urlProblem = nil
        model.directory.setRelay(for: record.fp, enabled: relayOn ? nil : false,
                                 url: text.isEmpty ? nil : RelayDefaults.normalizedBaseURL(text)?.absoluteString)
    }
}
