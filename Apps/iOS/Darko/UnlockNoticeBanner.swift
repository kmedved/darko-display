// Adapted from Duo Desktop app/DuoDesktop/SessionView.swift (the "Unlock automatically" notice) at 8249be0. MIT,
// Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.5): a banner of its own over the session (`SessionContainer`), shown while
// the session's `AutoUnlockController` has a notice (why a locked Mac wasn't unlocked, or that it stopped after a
// wrong password); never covers the picture's middle, and closes with its button.
import DuoDerived
import SwiftUI

struct UnlockNoticeBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .font(.title3)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("darko.unlockNotice.dismiss")
        }
        .padding(.leading, 16)
        .padding(.vertical, 6)
        .padding(.trailing, 4)
        .frame(maxWidth: 520)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("darko.unlockNotice")
    }
}

/// A non-blocking line over the session (the input lease's pause, Per-Window Aa's minimum size): it never takes a
/// touch, so the picture under it stays usable.
struct SessionStatusBanner: View {
    let text: String
    let symbol: String
    var id: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .allowsHitTesting(false)
            // One element (its icon and text read as one line), so the identifier names the line, not each part.
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(id)
    }
}
