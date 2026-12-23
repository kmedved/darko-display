// Derived from Sill (github.com/Saffsanity/sill) iOSClient/StreamClient.swift (its "The Mac's menus" extension) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

public import DarkoCore

/// One session's Mac menus: the top level the Host last sent (`state`), the menus opened and waiting
/// for their items, and presses. The iPad's bar and the Menus button's pull-down (MacMenuElements) both
/// run through it. Main actor.
@MainActor
public final class MacMenuModel {
    public private(set) var state = MacMenuState()
    /// Where menus come from (the session's glue). Weak: the glue owns the model.
    public weak var source: (any MacMenuSource)?
    /// The top level changed (the bar is rebuilt and the button's menu replaced: MacMenuHub.menusChanged),
    /// or a bar menu found no menu of its title in the current top level.
    public var onTopChanged: (@MainActor (MacMenuModel) -> Void)?
    /// A press not made, in words for VoiceOver's announcement (the glue adds a warning haptic).
    public var onRefusal: (@MainActor (String) -> Void)?

    private struct Key: Hashable {
        let path: [UInt16]
        let title: String
        let version: UInt32
    }
    /// The menus opened and waiting for their items, each with every opening that joined it.
    private var waiting: [Key: [CheckedContinuation<MacMenuState.Content, Never>]] = [:]

    public init(source: (any MacMenuSource)? = nil) {
        self.source = source
    }

    /// The openings waiting for their items now.
    public var waitingCount: Int { waiting.values.reduce(0) { $0 + $1.count } }

    // MARK: From the Host

    /// A top level from the Host (the subscription's answer or a push), with the words to show for it when there
    /// are any. Rule 2: what was asked of another tree settles here; a top level older than the current one
    /// (overtaken on another stream) is dropped, and nothing waiting is settled for it.
    public func receiveTop(_ top: DarkoMenuBarTree, note: String? = nil) {
        guard state.accepts(top) else { return }
        let changed = state.receive(top, note: note)
        for key in Array(waiting.keys) where key.version != top.version {
            settle(key, .message(MacMenuState.changedNote))
        }
        if changed { onTopChanged?(self) }
    }

    /// The connection ended (rule 9): every waiting menu settles with "Not connected.", and nothing of
    /// the connection is kept.
    public func reset() {
        let hadMenus = state.hasMenus
        state = MacMenuState()
        for key in Array(waiting.keys) { settle(key, .message(MacMenuState.notConnected)) }
        if hadMenus { onTopChanged?(self) }
    }

    // MARK: From the Viewer

    /// A menu of the top level opened, in the iPad's bar or the Menus button's pull-down: built at
    /// `builtPath` under `title` from some earlier top level (another session's, perhaps), it asks
    /// by its title when the current top level's menu there has another (rule 11), since UIKit rebuilds
    /// the bar lazily. With no menu of that title now, the menus changed, and the bar is asked for a
    /// rebuild again.
    public func openTopMenu(builtPath: [UInt16], title: String) async -> MacMenuState.Content {
        guard let current = state.version else { return .message(MacMenuState.notConnected) }
        guard let asked = state.barMenuPath(builtPath: builtPath, title: title) else {
            onTopChanged?(self)
            return .message(MacMenuState.changedNote)
        }
        return await open(path: asked, title: title, version: current)
    }

    /// The menu at `path`, shown as `title`, in `version` (its row's): settled at once (rules 1, 5, 7), joined
    /// to the same menu's waiting fetch (rule 3), or asked of the source.
    public func open(path: [UInt16], title: String, version: UInt32) async -> MacMenuState.Content {
        if let content = state.settled(path: path, version: version) { return content }
        let key = Key(path: path, title: title, version: version)
        return await withCheckedContinuation { (c: CheckedContinuation<MacMenuState.Content, Never>) in
            if waiting[key] != nil {
                waiting[key]?.append(c)
                return
            }
            waiting[key] = [c]
            guard let source else {
                settle(key, .message(MacMenuState.notConnected))
                return
            }
            Task { @MainActor in
                let answer = await source.fetch(path: path, shownTitle: title, version: version)
                self.settle(key, self.state.content(for: answer, version: version))
            }
        }
    }

    /// An item chosen in a menu: the press, with the version and the app its row came in, or a refusal
    /// told at once (the app not answering on the Mac: rule 8). Returns once the source answered.
    public func choose(_ row: MacMenuState.Row) async {
        guard state.canPress(row) else { return }
        func refuse(_ note: String) { onRefusal?("Couldn’t choose \(row.title). \(note)") }
        if state.stale { return refuse(state.note ?? MacMenuState.changedNote) }
        guard let source else { return refuse(MacMenuState.notConnected) }
        if case .refused(let note) = await source.press(path: row.path, shownTitle: row.title, version: row.version, appPID: row.appPID) {
            refuse(MacMenuState.clean(note.text) ?? MacMenuState.changedNote)
        }
    }

    /// Every opening waiting on `key` gets `content`, once.
    private func settle(_ key: Key, _ content: MacMenuState.Content) {
        for c in waiting.removeValue(forKey: key) ?? [] { c.resume(returning: content) }
    }
}
