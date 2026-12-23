// Derived from Sill (github.com/Saffsanity/sill) iOSClient/MacMenuElements.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
public import UIKit

/// The one builder of the Mac's menus as UIKit menu elements, for the iPad's menu bar (MacMenuBar) and
/// for the Menus button's pull-down: both run the same deferred elements, so a menu is fetched from the
/// Mac when it opens, and fresh every time. Main actor.
///
/// Measured, what breaks the main menu: an inserted element whose shortcut, identifier or
/// action and property list equals one the root holds makes UIKit drop the whole insertion silently,
/// and duplicates among the inserted elements throw. So:
/// 1. No `UIKeyCommand` and no `UICommand`, ever: the leaves are `UIAction`s, and the Mac's shortcut is
///    only their subtitle. Nothing can then clash with the root's shortcuts or repeat, and no key a
///    user presses with nothing first responder can reach a Mac menu. The Mac's shortcuts reach the Mac
///    as keys, through the canvas's keyboard.
/// 2. Identifiers only on the menus inserted in the bar (`barIdentifier`, from the Mac menu's index,
///    which MacMenuState keeps unique): every nested menu, action and deferred element, and the
///    pull-down's menus, get none, and UIKit makes unique ones. MacMenuBar inserts at most once per build.
/// 3. Leaves press through the model, which sends the version and the app the row came from. Handlers
///    and providers hold the model weakly: a window closed with its menu open leaves nothing behind.
/// 4. A disabled submenu is a disabled action without children: a disabled Mac menu cannot open.
/// 5. Every submenu holds exactly one uncached deferred element, whose provider asks the model for the
///    menu's current items (the placeholder covers the round trip) and is completed once, on the main
///    actor. A menu of the top level asks by the title it was built with when the top level has moved
///    since (MacMenuState rule 11): the bar is rebuilt lazily.
/// 6. Sections are untitled inline menus; a note, "No items" or "‹n› more on the Mac" is one disabled
///    action.
@MainActor
public enum MacMenuElements {
    /// The top level: one menu per Mac menu, each holding one deferred element. `barIdentifiers`: the
    /// iPad's bar, whose menus carry `barIdentifier`s and never change shape while stale (each then holds
    /// the note, from its deferred element). The pull-down (false) draws a stale or a disabled Mac menu as
    /// a disabled row, after the note, which is a section of its own: a dimmed line of words just above
    /// the dimmed menus would read as one more of them.
    public static func topMenus(_ model: MacMenuModel, barIdentifiers: Bool) -> [UIMenuElement] {
        let state = model.state
        var out: [UIMenuElement] = []
        if !barIdentifiers, let note = state.note {
            out.append(UIMenu(title: "", options: .displayInline, children: [noteAction(note)]))
        }
        for row in state.menus {
            if !barIdentifiers, state.stale || !row.enabled {
                out.append(UIAction(title: row.title, attributes: .disabled) { _ in })
                continue
            }
            out.append(UIMenu(title: row.title, identifier: barIdentifiers ? barIdentifier(row.path[0]) : nil,
                              children: [deferred(for: row, isTopLevel: true, model: model)]))
        }
        return out
    }

    /// The one deferred element of the menu `row` opens: uncached, so its provider runs each time the
    /// menu opens, and asks the model for the menu's current items. `isTopLevel`: one of the Mac's menus, which
    /// asks by its title if the top level has moved since (rule 11); a submenu of a fetched menu asks in the
    /// version its row came in.
    private static func deferred(for row: MacMenuState.Row, isTopLevel: Bool, model: MacMenuModel) -> UIDeferredMenuElement {
        UIDeferredMenuElement.uncached { [weak model] completion in
            Task { @MainActor in
                guard let model else { completion([noteAction(MacMenuState.notConnected)]); return }
                let content = isTopLevel ? await model.openTopMenu(builtPath: row.path, title: row.title)
                                         : await model.open(path: row.path, title: row.title, version: row.version)
                completion(elements(content, model: model))
            }
        }
    }

    /// A menu's contents once its fetch is settled.
    private static func elements(_ content: MacMenuState.Content, model: MacMenuModel) -> [UIMenuElement] {
        switch content {
        case .message(let text):
            return [noteAction(text)]
        case .sections(let sections):
            return sections.map { section in
                UIMenu(title: "", options: .displayInline, children: section.map { element($0, model: model) })
            }
        }
    }

    /// The identifier of the bar's menu for the Mac menu at bar index `index`: unique within a build,
    /// since MacMenuState keeps each index of the top level once.
    private static func barIdentifier(_ index: UInt16) -> UIMenu.Identifier { UIMenu.Identifier("darko.macmenu.\(index)") }

    /// Words in a menu: disabled, so they can never be chosen. A note that ends in a parenthesis, as the
    /// Host's "Allow Darko Host to control the Mac (System Settings › Privacy & Security › …)." does,
    /// shows it as the subtitle: a menu cuts a long title short at its third line,
    /// and the part cut would be where to look.
    public static func noteAction(_ text: String) -> UIAction {
        let body = text.hasSuffix(").") ? String(text.dropLast()) : text
        if body.hasSuffix(")"), let open = body.range(of: " (", options: .backwards) {
            let title = String(body[..<open.lowerBound])
            let subtitle = String(body[open.upperBound..<body.index(before: body.endIndex)])
            if !title.isEmpty, !subtitle.isEmpty {
                return UIAction(title: title + (text.hasSuffix(").") ? "." : ""), subtitle: subtitle, attributes: .disabled) { _ in }
            }
        }
        return UIAction(title: text, attributes: .disabled) { _ in }
    }

    private static func element(_ row: MacMenuState.Row, model: MacMenuModel) -> UIMenuElement {
        switch row.kind {
        case .note:
            return noteAction(row.title)
        case .item:
            let state: UIMenuElement.State
            switch row.mark {
            case .off: state = .off
            case .on: state = .on
            case .mixed: state = .mixed
            }
            return UIAction(title: row.title, subtitle: row.key, attributes: row.enabled ? [] : .disabled,
                            state: state) { [weak model] _ in
                guard let model else { return }
                Task { @MainActor in await model.choose(row) }
            }
        case .submenu:
            guard row.enabled else { return UIAction(title: row.title, attributes: .disabled) { _ in } }
            return UIMenu(title: row.title, children: [deferred(for: row, isTopLevel: false, model: model)])
        }
    }
}
#endif
