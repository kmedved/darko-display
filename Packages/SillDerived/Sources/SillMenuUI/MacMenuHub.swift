// Derived from Sill (github.com/Saffsanity/sill) iOSClient/MacMenuHub.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: public and main-actor; the focus rule (exactly one window scene → its session) is pure over injected scene keys (ObjectIdentifier) and an injected rebuild, so macOS `swift test` checks it; it holds MacMenuModels (weakly) instead of StreamClients; the UIKit parts (the connected window scenes, the scene notifications, UIMenuSystem's rebuild, a UIWindow's scene, hasMenuBar) are wrapped in #if os(iOS), and hasMenuBar needs no #available (the deployment target is iOS 27); WindowSessionObserver, DeviceIdleTimer, PictureInPictureHub and the DEBUG second window are left out (the app's glue reports a window's scene).
// SPDX-License-Identifier: Apache-2.0

import Foundation
#if os(iOS)
public import UIKit
#endif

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
    /// The app's one hub (iOS: the connected window scenes and UIMenuSystem's rebuild).
    public static let shared = MacMenuHub()

    /// Each scene's session (weak: a closed window leaves nothing).
    private struct Entry {
        weak var model: MacMenuModel?
        let scene: ObjectIdentifier
    }
    private var entries: [Entry] = []
    /// The window scenes connected now (iOS: `.windowApplication` scenes).
    private let windowScenes: @MainActor () -> [ObjectIdentifier]
    /// Asks for the main menu's rebuild (iOS, on an iPad: `UIMenuSystem.main.setNeedsRebuild()`).
    private let requestRebuild: @MainActor () -> Void
    #if os(iOS)
    private var observers: [any NSObjectProtocol] = []
    #endif

    public init(windowScenes: @escaping @MainActor () -> [ObjectIdentifier],
                requestRebuild: @escaping @MainActor () -> Void) {
        self.windowScenes = windowScenes
        self.requestRebuild = requestRebuild
    }

    private convenience init() {
        #if os(iOS)
        self.init(windowScenes: { Self.connectedWindowScenes().map(ObjectIdentifier.init) },
                  requestRebuild: { if Self.hasMenuBar { UIMenuSystem.main.setNeedsRebuild() } })
        for name in [UIScene.willConnectNotification, UIScene.didDisconnectNotification, UIScene.didActivateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MacMenuHub.shared.scenesChanged() }
            })
        }
        #else
        self.init(windowScenes: { [] }, requestRebuild: {})
        #endif
    }

    /// The session whose menus the bar shows, or none and why (the console's words).
    public var focus: (model: MacMenuModel?, why: String) {
        let scenes = windowScenes()
        guard scenes.count == 1, let scene = scenes.first else {
            return (nil, scenes.isEmpty ? "no window" : "\(scenes.count) windows: each one's Menus button has its own session's")
        }
        entries.removeAll { $0.model == nil }
        guard let model = entries.first(where: { $0.scene == scene })?.model else {
            return (nil, "no session in the window")
        }
        return (model, "")
    }

    /// The session of the app's one window, whose menus the bar shows.
    public var focused: MacMenuModel? { focus.model }

    /// A session's screen moved into the window of `scene` (nil: out of every window).
    public func session(_ model: MacMenuModel, scene: ObjectIdentifier?) {
        entries.removeAll { $0.model == nil || $0.model === model }
        if let scene { entries.append(Entry(model: model, scene: scene)) }
        requestRebuild()
    }

    /// `model`'s top level changed, or its session ended, or one of its bar menus found no menu of its
    /// title in the current top level.
    public func menusChanged(_ model: MacMenuModel) {
        guard model === focused else { return }
        requestRebuild()
    }

    /// A scene connected, went, or came forward.
    public func scenesChanged() { requestRebuild() }

    #if os(iOS)
    /// A session's screen moved into `window` (nil: out of every window).
    public func session(_ model: MacMenuModel, window: UIWindow?) {
        session(model, scene: window?.windowScene.map(ObjectIdentifier.init))
    }

    /// Whether this device has the iPadOS menu bar the Mac's menus are inserted in (iPadOS 26 or later,
    /// which the deployment target guarantees).
    public static var hasMenuBar: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private static func connectedWindowScenes() -> [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
    }
    #endif
}
