// Derived from Sill (github.com/Saffsanity/sill) iOSClient/SillAppDelegate.swift at 16a7d44 (its MacMenuBar enum; the app delegate's buildMenu(with:) is the app's glue). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: wrapped in #if os(iOS); public and main-actor, with no @available (the deployment target is iOS 27); only Sill's default `.perMenu` layout (the Mac's menus right after View, else before Window, else at the root's end), so the `.replace` and `.one` layouts, -SillMenuBarLayout and the S3 harness flags are left out; the focus comes from an injected MacMenuHub (MacMenuModel in place of StreamClient); the DEBUG dump reads -DarkoMenuDump; `build` returns its console line.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
public import UIKit

/// Where the Mac's menus go in the iPad's menu bar, and how. The app's UIResponder (darko-display's
/// PushRegistration) overrides `buildMenu(with:)`: `super`, then `guard builder.system == .main`, then
/// `MacMenuBar.build(builder)`.
///
/// Every insertion is one `insertElements` call with all the Mac's menus in their order, right after
/// the iPad's View (the HIG's place for an app's own menus; the app's own menus stay), next to an anchor
/// looked up first (`menu(for:)`): UIMenuBuilder's headers do not say what an insertion next to a missing
/// identifier does, so none is ever made, and the root's end is the last resort. And at most once per
/// build: if the first menu's identifier is there already, nothing is inserted (a second insertion would
/// be a duplicate, which throws, or a conflict with the root, which drops the whole insertion). The Mac's
/// menus are never told apart or merged by title: the Mac's Window and the iPad's stay two menus. No
/// `UIKeyCommand` or `UICommand` is ever inserted (MacMenuElements rule 1).
///
/// Nothing is inserted on an iPhone (there the main menu only feeds the ⌘ list of key commands, and the
/// Mac's menus have none), while the app has more than one window (MacMenuHub: nothing says which
/// window's session the bar's choices would reach), or when the window's session has no menus.
@MainActor
public enum MacMenuBar {
    /// One build of the main menu: the menus of the session in the app's one window, if it has any.
    /// What it did, for the console.
    @discardableResult
    public static func build(_ builder: any UIMenuBuilder, hub: MacMenuHub = .shared) -> String {
        guard MacMenuHub.hasMenuBar else { return "nothing inserted (not an iPad)" }
        let focus = hub.focus
        var line = "nothing inserted (\(focus.why))"
        if let model = focus.model {
            if model.state.menus.isEmpty {
                line = "nothing inserted (the session has no menus)"
            } else {
                line = insert(MacMenuElements.topMenus(model, barIdentifiers: true), into: builder)
            }
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "DarkoMenuDump") { dump(builder) }
        #endif
        return line
    }

    /// Inserts the Mac's menus after View (else before Window, else at the root's end), once per build;
    /// what it did, for the console.
    public static func insert(_ menus: [UIMenuElement], into builder: any UIMenuBuilder) -> String {
        guard let first = menus.first as? UIMenu else { return "nothing inserted (no menus)" }
        guard builder.menu(for: first.identifier) == nil else { return "nothing inserted (already in this build)" }
        let place: String
        if builder.menu(for: .view) != nil {
            builder.insertElements(menus, afterMenu: .view)
            place = "after View"
        } else if builder.menu(for: .window) != nil {
            builder.insertElements(menus, beforeMenu: .window)
            place = "before Window"
        } else if builder.menu(for: .root) != nil {
            builder.insertElements(menus, atEndOfMenu: .root)
            place = "at the end of the bar"
        } else {
            return "nothing inserted (no root menu)"
        }
        return "\(menus.count) Mac menu\(menus.count == 1 ? "" : "s") \(place)"
    }

    #if DEBUG
    /// `-DarkoMenuDump 1`: the root after each build, on the console.
    public static func dump(_ builder: any UIMenuBuilder) {
        guard let root = builder.menu(for: .root) else { print("menubar: dump: no root menu"); return }
        func walk(_ e: UIMenuElement, _ depth: Int) {
            let pad = String(repeating: "  ", count: depth)
            if let m = e as? UIMenu {
                print("menubar: \(pad)MENU '\(m.title)' id=\(m.identifier.rawValue) n=\(m.children.count)")
                m.children.forEach { walk($0, depth + 1) }
            } else if let k = e as? UIKeyCommand {
                print("menubar: \(pad)KEY '\(k.title)' input=\(k.input ?? "nil")")
            } else if let c = e as? UICommand {
                print("menubar: \(pad)COMMAND '\(c.title)' action=\(NSStringFromSelector(c.action))")
            } else if let a = e as? UIAction {
                print("menubar: \(pad)ACTION '\(a.title)'")
            } else if e is UIDeferredMenuElement {
                print("menubar: \(pad)DEFERRED")
            } else {
                print("menubar: \(pad)OTHER \(type(of: e)) '\(e.title)'")
            }
        }
        print("menubar: dump begins")
        walk(root, 0)
        print("menubar: dump ends")
    }
    #endif
}
#endif
