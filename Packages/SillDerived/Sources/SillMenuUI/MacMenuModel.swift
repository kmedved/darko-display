// Derived from Sill (github.com/Saffsanity/sill) iOSClient/StreamClient.swift at 16a7d44 (its "The Mac's menus" extension: fetchTopMenu, fetchMenu, pressMenuItem, receiveMenus, menuRefused, finishMenus). Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: a main-actor class of its own over MacMenuState and the async MacMenuSource instead of StreamClient's wire messages; a menu's opening is an async call returning its content, equal fetches join one request (rule 3) through continuations, a new top level of another version settles the waiting ones of older versions at once (rule 2), one older than the current version settling nothing and `reset` settles all with "Not connected." (rule 9); the timeout is the source's; the haptic and VoiceOver's announcement are the glue's, through onRefusal; DEBUG's mock answers and console lines are left out. Pure: Foundation only, every platform.
// SPDX-License-Identifier: Apache-2.0

import Foundation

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
    /// A press not made: the glue's warning haptic and VoiceOver's announcement (`announcement`).
    public var onRefusal: (@MainActor (MacMenuState.Refusal) -> Void)?

    private struct Key: Hashable {
        let path: [Int]
        let title: String
        let version: UInt32
    }
    /// The menus opened and waiting for their items, each with every opening that joined it.
    private var waiting: [Key: [CheckedContinuation<MacMenuState.Content, Never>]] = [:]

    public init(source: (any MacMenuSource)? = nil) {
        self.source = source
    }

    /// The menus waiting for their items now (joined openings counted once each).
    public var waitingCount: Int { waiting.values.reduce(0) { $0 + $1.count } }

    // MARK: From the Host

    /// A top level from the Host (the subscription's answer or a push). Rule 2: what was asked of
    /// another tree settles here; a top level older than the current one (overtaken on another stream) is
    /// dropped, and nothing waiting is settled for it.
    public func receiveTop(_ top: MacMenuTop) {
        guard state.accepts(top) else { return }
        let changed = state.receive(top)
        for key in Array(waiting.keys) where key.version != top.version {
            settle(key, .message(MacMenuState.changedNote))
        }
        if changed { onTopChanged?(self) }
    }

    /// The connection ended (rule 9): every waiting menu settles with "Not connected.", and nothing of
    /// the connection is kept.
    public func reset() {
        let hadMenus = state.hasMenus
        state.reset()
        for key in Array(waiting.keys) { settle(key, .message(MacMenuState.notConnected)) }
        if hadMenus { onTopChanged?(self) }
    }

    // MARK: From the Viewer

    /// A menu of the top level opened, in the iPad's bar or the Menus button's pull-down: built at
    /// `builtPath` under `title` from the top level of `builtVersion` (another session's, perhaps), it asks
    /// by its title when the current top level's menu there has another (rule 11), since UIKit rebuilds
    /// the bar lazily. With no menu of that title now, the menus changed, and the bar is asked for a
    /// rebuild again.
    public func openTopMenu(builtPath: [Int], title: String, builtVersion: UInt32) async -> MacMenuState.Content {
        guard let current = state.version else { return .message(MacMenuState.notConnected) }
        guard let asked = state.barMenuPath(builtPath: builtPath, title: title) else {
            onTopChanged?(self)
            return .message(MacMenuState.changedNote)
        }
        return await open(path: asked, title: title, version: current)
    }

    /// A submenu of a fetched menu opened: asked in the version its row came in.
    public func openMenu(_ row: MacMenuState.Row) async -> MacMenuState.Content {
        guard !row.path.isEmpty else { return .message(MacMenuState.changedNote) }
        return await open(path: row.path, title: row.title, version: row.version)
    }

    /// The menu at `path`, shown as `title`, in `version`: settled at once (rules 1, 5, 7), joined to the
    /// same menu's waiting fetch (rule 3), or asked of the source.
    public func open(path: [Int], title: String, version: UInt32?) async -> MacMenuState.Content {
        let key: Key
        switch state.fetch(path: path, title: title, version: version) {
        case .settled(let content):
            return content
        case .ask(let p, let t, let v):
            key = Key(path: p, title: t, version: v)
        }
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
                let answer = await source.fetch(path: key.path, shownTitle: key.title, version: key.version)
                self.settle(key, self.state.content(for: answer, version: key.version))
            }
        }
    }

    /// An item chosen in a menu: the press, with the version and the app its row came in, or a refusal
    /// told at once (the app not answering on the Mac). Returns once the source answered.
    public func choose(_ row: MacMenuState.Row) async {
        switch state.press(row) {
        case nil:
            return
        case .refused(let refusal)?:
            onRefusal?(refusal)
        case .send(let path, let title, let version, let appPID)?:
            guard let source else {
                onRefusal?(MacMenuState.Refusal(title: row.title, id: row.id, note: MacMenuState.notConnected, byMac: false))
                return
            }
            let outcome = await source.press(path: path, shownTitle: title, version: version, appPID: appPID)
            if case .refused(let note) = outcome {
                let text = MacMenuState.clean(note.text, limit: MacMenuState.noteLimit) ?? MacMenuState.changedNote
                onRefusal?(MacMenuState.Refusal(title: row.title, id: row.id, note: text, byMac: true))
            }
        }
    }

    /// Every opening waiting on `key` gets `content`, once.
    private func settle(_ key: Key, _ content: MacMenuState.Content) {
        guard let continuations = waiting.removeValue(forKey: key) else { return }
        for c in continuations { c.resume(returning: content) }
    }
}
