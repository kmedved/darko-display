// Derived from Sill (github.com/Saffsanity/sill) iOSClient/MacMenuHub.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
public import UIKit

/// Which session's Mac menus the iPad's menu bar shows, and when it is rebuilt. One per process; main
/// actor.
///
/// The app can have several windows (scenes), each with its own session, and the bar is one for the
/// app. A window's key status says nothing about which of them the bar's choices would reach: every
/// window is key in its own scene. So the bar shows the menus of the app's one window, while exactly
/// one window scene is connected; with two or more it shows none of them (a choice could reach a
/// session the user is not looking at), and each window's Menus button still has its own session's.
/// The glue tells the hub which session each window holds (`session(_:scene:)`); a scene connecting,
/// going or coming forward, and a session whose top level changes or ends, ask UIKit for a rebuild when
/// they can change what the bar shows. UIKit rebuilds lazily (at the next key event or focus change), so
/// the bar can hold an older top level for a while; each of its menus then asks by the title it was
/// built with (MacMenuState rule 11), and one the current top level lacks asks for another rebuild.
@MainActor
public final class MacMenuHub {
    /// The app's one hub.
    public static let shared = MacMenuHub()

    /// Each scene's session (weak: a closed window leaves nothing).
    private struct Entry {
        weak var model: MacMenuModel?
        let scene: ObjectIdentifier
    }
    private var entries: [Entry] = []
    private var observers: [any NSObjectProtocol] = []

    private init() {
        for name in [UIScene.willConnectNotification, UIScene.didDisconnectNotification, UIScene.didActivateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MacMenuHub.shared.scenesChanged() }
            })
        }
    }

    /// The session whose menus the bar shows, or none and why (the console's words).
    var focus: (model: MacMenuModel?, why: String) {
        let windows = UIApplication.shared.connectedScenes.filter { $0 is UIWindowScene && $0.session.role == .windowApplication }
        guard windows.count == 1, let scene = windows.first.map(ObjectIdentifier.init) else {
            return (nil, windows.isEmpty ? "no window" : "\(windows.count) windows: each one's Menus button has its own session's")
        }
        guard let model = entries.first(where: { $0.scene == scene && $0.model != nil })?.model else {
            return (nil, "no session in the window")
        }
        return (model, "")
    }

    /// A session's screen moved into the window of `scene` (nil: out of every window).
    public func session(_ model: MacMenuModel, scene: ObjectIdentifier?) {
        entries.removeAll { $0.model == nil || $0.model === model }
        if let scene { entries.append(Entry(model: model, scene: scene)) }
        scenesChanged()
    }

    /// A session's screen moved into `window` (nil: out of every window).
    public func session(_ model: MacMenuModel, window: UIWindow?) {
        session(model, scene: window?.windowScene.map(ObjectIdentifier.init))
    }

    /// `model`'s top level changed, or its session ended, or one of its bar menus found no menu of its
    /// title in the current top level.
    public func menusChanged(_ model: MacMenuModel) {
        if model === focus.model { scenesChanged() }
    }

    /// A scene connected, went, or came forward: the bar is rebuilt.
    public func scenesChanged() {
        if Self.hasMenuBar { UIMenuSystem.main.setNeedsRebuild() }
    }

    /// Whether this device has the iPadOS menu bar the Mac's menus are inserted in.
    static var hasMenuBar: Bool { UIDevice.current.userInterfaceIdiom == .pad }
}
#endif
