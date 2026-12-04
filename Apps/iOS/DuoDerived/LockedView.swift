// Adapted from Duo Desktop app/DuoDesktop/AboutView.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: only `LockedView`; backed by `DuoDerived.AppLock` / `UnlockMethod` (Packages/DarkoKit);
// names Darko; the automatic request is asked here when due (`AppLock.autoUnlockIfDue`, spent once per launch or
// real return, so the system's own Face ID sheet never re-asks); a progress spinner while a request is up; it lays
// out down to the iPhone
// Duo cover display (466 × 678 pt, sideways too) by scrolling instead of clipping, covers the whole display, swallows
// every touch and is VoiceOver-modal; Settings opens through SwiftUI's `openURL`. Identifiers `darko.locked`,
// `darko.unlockButton`, `darko.unlockMessage`, `darko.biometryRefused`.
import DuoDerived
import SwiftUI
import UIKit

/// What the screen shows while the app is locked: nothing of the Macs, one button. Put it over every layout
/// (`.overlay { if lock.locked { LockedView(lock: lock) } }`), the cover display included.
struct LockedView: View {
    let lock: AppLock
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Read from the kept device read (`UnlockMethod.Device`), never from LocalAuthentication in the body.
        let method = UnlockMethod.current
        let refused = UnlockMethod.refused
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: method.symbol)
                        .font(.system(size: 56))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("\(UnlockMethod.appName) is Locked")
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Button {
                        Task { await lock.unlock() }
                    } label: {
                        HStack(spacing: 8) {
                            if lock.busy { ProgressView() }
                            // White on the accent fill, forced so the system never picks a dark label. Busy, the
                            // button is disabled and its fill grey: the system's own label colour reads there (Carbon
                            // Tier 3), white would not.
                            Text(method.unlockButton).foregroundStyle(lock.busy ? Color.primary : Color.white)
                        }
                        .frame(minWidth: 220, minHeight: KeyLook.minTouch)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(lock.busy)
                    .accessibilityIdentifier("darko.unlockButton")
                    if let m = lock.message {
                        Text(m)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("darko.unlockMessage")
                    }
                    // Face ID refused for the app ("Don't Allow"): say so, and the way back.
                    if let r = refused {
                        Text(r.refusedText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("darko.biometryRefused")
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .font(.footnote)
                        .frame(minHeight: KeyLook.minTouch)
                    }
                }
                .padding(32)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        // Nothing under the lock takes a touch or a VoiceOver focus.
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("darko.locked")
        // The one automatic request per launch or real return (the lock spends it; a cancelled one leaves this screen
        // and its button).
        .task { await lock.autoUnlockIfDue(sceneActive: scenePhase == .active) }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await lock.autoUnlockIfDue(sceneActive: true) }
        }
    }
}
