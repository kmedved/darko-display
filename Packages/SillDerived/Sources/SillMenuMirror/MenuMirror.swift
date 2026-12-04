// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/MenuMirror.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: public, compiled on every platform (no Accessibility here: every read is the injected MenuReading's, so a fake reader stands in for tests); one subscriber (the Glass Act session) in place of NWConnections and StreamServer, so the subscription, fetches and presses are async calls that return their answer (MirroredMenu, MenuMirror.PressAnswer) and a changed top level goes out through onTopLevel; versions are UInt32; requests are served one at a time through a Task chain that returns each one's answer; a top-level read and a menu's read are two awaits (the version checked between them) instead of one hop on the reader's queue; the press is refused before any Accessibility call while locked, for another version or app, for the Apple menu, a bar menu, a path deeper than 8, an empty title, a stale app, past 4 presses a second, or past its Viewer's wait (darko-display's order), and all of that, the session's own word (`canCommit`) and the capture's app are asked again right before AXPress (as the reader is called, and by the reader once the item is found); a lock (`screenLockChanged`, or `isLocked` found true at any check) or a target change drops every kept read at once, a read under way across one is not kept, and a fetch that finds the Mac locked after its read answers `locked`, never a kept tree; the clock and the revalidation wait are injectable; Stats and print are replaced by `counters` and an injected log; clientRevoked and cutOff become the subscription's generation (an unsubscribe drops what was queued before it).
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The streamed app's menus, for the one Viewer session that subscribed (Sill's docs/menu-bar-plan.md
/// §4.4).
///
/// Main actor: the target, the version, the top level, the kept elements and the cache are its
/// state. Every Accessibility call is the reader's; none is made here. Nothing is read until the
/// session subscribes: with no subscriber a target change costs one comparison.
///
/// Requests are served one at a time, in arrival order: a fetch's activation and read, a press, a
/// subscription's read. So the answers follow the requests, and no two reads of one app overlap.
/// Target and version change at once (`setTarget`); every step that waited checks them again, and a
/// read that comes back for another version is dropped. A fetch whose turn comes after its Viewer has
/// stopped waiting (`RequestDeadline`) is not read, a press that late is refused, and only the
/// subscriber is served: a request after an unsubscribe is answered at once, and one queued before it
/// is dropped at its turn, unread and unpressed.
///
/// Within one version a path names one item. A fetch and a press carry the title the Viewer showed,
/// and nothing is read or pressed where that title is not the item's now. The submenus read in a
/// version are recorded with their titles (`SubmenuRecord`): a read that finds another one at a
/// recorded place, or a walk from the bar that meets one, means the app changed its menus in place,
/// and the version moves (`treeChanged`), so no older paths are served against the new tree.
@MainActor
public final class MenuMirror {
    /// The app whose menus are mirrored.
    public struct Target: Equatable, Sendable {
        public let pid: Int32
        public let app: String
        public let bundleID: String?
        /// The streamed window, for a window source: another window of the same app keeps the version
        /// (the same menus) but not the cache (its key window, so its states, changed).
        public var window: UInt32?

        public init(pid: Int32, app: String, bundleID: String? = nil, window: UInt32? = nil) {
            self.pid = pid; self.app = app; self.bundleID = bundleID; self.window = window
        }
    }

    /// A press's answer: MENUBAR_RESULT without its token.
    public struct PressAnswer: Equatable, Sendable {
        public var version: UInt32
        public var outcome: MenuOutcome
        /// Words the Viewer shows ("" when pressed).
        public var note: String
        public init(version: UInt32, outcome: MenuOutcome, note: String = "") {
            self.version = version; self.outcome = outcome; self.note = note
        }
    }

    /// What the mirror did, for the Host's counters.
    public struct Counters: Equatable, Sendable {
        public var topReads = 0
        public var menuReads = 0
        public var cached = 0
        public var refused = 0
        public var presses = 0
        public var axTimeouts = 0
        public init() {}
    }

    private let reader: any MenuReading
    private let clock: @MainActor () -> Double
    private let sleep: @MainActor (Double) async -> Void

    /// Before a read or a press of a window source: its app active and the window key (the glue's
    /// `focusForMenus`). True when the app is frontmost as it returns; true at once for the Desktop.
    public var prepare: @MainActor () async -> Bool = { true }
    /// The app behind the current capture, asked when the session subscribes (the glue tells the
    /// mirror of changes only while someone subscribes; earlier ones cost nothing).
    public var currentTarget: @MainActor () -> Target? = { nil }
    /// The Mac is locked or off console (ScreenLockMonitor): nothing is read, activated or pressed, and
    /// no kept read answers. Checked at arrival, at each request's turn, after each wait, and right before
    /// AXPress; found true, every kept read goes (`invalidateCache`).
    public var isLocked: @MainActor () -> Bool = { false }
    /// The session's own last word on a press (its connection still the subscriber's, its peer still
    /// allowed the menus, the Mac unlocked), asked as late as can be: after its app came forward, and by
    /// the reader once the item is found, right before AXPress. Nil presses; a refusal (`.notAllowed`,
    /// `.locked`, `.changed`) is the press's answer, and nothing is pressed.
    public var canCommit: @MainActor () -> MenuRefusal? = { nil }
    /// A changed top level for the subscriber (the glue pushes it with token 0). Never the answer to
    /// the subscription itself, and never one equal to the last sent.
    public var onTopLevel: (@MainActor (MirroredMenu) -> Void)?
    /// The session subscribed (true) or left (false).
    public var onSubscribedChanged: (@MainActor (Bool) -> Void)?
    /// One line for the Host's log.
    public var log: (@MainActor (String) -> Void)?

    public private(set) var target: Target?
    /// From 1 each launch: +1 whenever the target changes, a re-read finds the top level changed, the
    /// tree changed below it, or the session leaves. Paths are good within one version only.
    public private(set) var version: UInt32 = 1
    public private(set) var subscribed = false
    public private(set) var counters = Counters()

    /// The top level as sent, and whether it has been read for this version.
    private var top: [MirroredMenuItem] = []
    private var topRead = false
    private var topLevel: TopLevel?
    /// The app did not answer a read within the timeout: presses are refused and fetches answered
    /// with `note`, until a read (each poll) succeeds again.
    private var stale = false
    private var note: String?
    /// The top level was refused for Accessibility: read again at each poll, so a grant shows the
    /// menus without a new capture.
    private var untrusted = false
    /// The element of every item read in this version, for presses and for reading its submenu, with
    /// its title (the Host's own, for the log). This version only; at most `MenuLimits.maxKept`.
    private struct Kept { let element: MenuElement; let title: String }
    private var elements: [MenuPath: Kept] = [:]
    private var cache = MenuCache()
    /// Moves whenever the cache is dropped (`invalidateCache`): a read under way then is not kept.
    private var cacheEpoch = 0
    private var submenus = SubmenuRecord()
    /// When the top level was last read, and each bar menu's element by its index: a fetch within a
    /// second of that read opens its menu without reading the top level again.
    private var topReadAt = -Double.infinity
    private var topElements: [Int: MenuElement] = [:]
    private var rate = RequestRate()
    /// The subscriber's worst round trip of a recent second, in ms: how long its Viewer waits.
    private var roundTrip: Int?
    /// The last top level the subscriber was sent.
    private var lastSent: MirroredMenu?
    private var chain: Task<Void, Never>?
    /// Requests queued or being served: while others wait behind a fetch, it opens its menu without
    /// reading the top level again (the titles it checks keep that safe).
    private var queued = 0
    private var retryQueued = false
    /// Moves at every unsubscribe: a request queued before it is dropped at its turn.
    private var generation = 0

    public init(reader: any MenuReading,
                clock: @escaping @MainActor () -> Double = { MenuClock.now() },
                sleep: @escaping @MainActor (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.reader = reader
        self.clock = clock
        self.sleep = sleep
    }

    // MARK: From the glue

    /// The app behind the current capture, when it may have changed: a new capture target, the
    /// Desktop's frontmost app. Equal to the current one: nothing. Otherwise the version moves and,
    /// while subscribed, the new top level is pushed once read (never an empty one in between: the
    /// Viewer's Menus button would flicker), or at once with no menus for no target.
    public func setTarget(_ t: Target?) {
        guard t != target else { return }
        let sameApp = adopt(t)
        guard subscribed else { return }
        if sameApp || t == nil { publishTop(); return }
        let v = version
        Task { @MainActor in
            await self.serial {
                guard await self.readTop(version: v) else { return }
                self.publishTop()
            }
        }
    }

    /// Makes `t` the target. The same app (another of its windows, or the Desktop with it in front)
    /// keeps the version, its menus and paths, but not the cache: its states were computed for
    /// another key window. Any other change moves the version. True for the same app.
    private func adopt(_ t: Target?) -> Bool {
        if let t, let old = target, t.pid == old.pid {
            target = t
            invalidateCache()
            return true
        }
        target = t
        newVersion()
        return false
    }

    /// MENUBAR_REQUEST with an empty path: the subscription, answered with the top level read now
    /// (even when this version's is known: nobody may have watched it change).
    public func subscribe() async -> MirroredMenu {
        if !subscribed {
            subscribed = true
            onSubscribedChanged?(true)
            // Until now the glue told the mirror nothing: take the current app, as setTarget would.
            let t = currentTarget()
            if t != target { _ = adopt(t) }
        }
        let g = generation
        return await serial {
            guard self.subscribed, g == self.generation else { return self.topMessage() }
            if self.target != nil { _ = await self.readTop(version: self.version) }
            let m = self.topMessage()
            self.lastSent = m
            return m
        }
    }

    /// The session unsubscribed or ended: let go of the app's elements and of what was read; the next
    /// subscription reads afresh, in a new version (nothing records any more what the paths of this
    /// one named). Requests still queued are dropped at their turn.
    public func unsubscribe() {
        guard subscribed else { return }
        subscribed = false
        generation += 1
        rate = RequestRate()
        roundTrip = nil
        lastSent = nil
        version &+= 1
        elements = [:]
        topElements = [:]
        topReadAt = -.infinity
        submenus.clear()
        invalidateCache()
        onSubscribedChanged?(false)
    }

    /// Drops every menu read kept for fetches (`MenuCache`): the next fetch of each reads afresh, and a
    /// read under way now is not kept (its answer still goes, unless the Mac is locked then). Done at
    /// every target change, unsubscribe, version move, press and lock.
    public func invalidateCache() {
        cache.clear()
        cacheEpoch &+= 1
    }

    /// The console locked or unlocked (the glue's ScreenLockMonitor, as it changes): every kept read
    /// goes at once, so nothing read on one side of a lock answers on the other.
    public func screenLockChanged(_ locked: Bool) {
        invalidateCache()
    }

    /// `isLocked`, which drops every kept read when true.
    private func lockedNow() -> Bool {
        guard isLocked() else { return false }
        invalidateCache()
        return true
    }

    /// The session's worst round trip of a recent second, about once a second (negative: none
    /// measured, and the last one measured stands).
    public func clientStats(rttMs: Int) {
        guard subscribed, rttMs >= 0 else { return }
        roundTrip = rttMs
    }

    /// The glue's poll (every couple of seconds while subscribed), one read at a time: the top level
    /// is read again while the app is shown as not answering (a read that succeeds clears that and
    /// pushes the top level), while this version's top level is unread (its read failed with a passing
    /// error), and while it was refused for Accessibility (a grant then shows the menus within a poll).
    public func polled() {
        guard subscribed, target != nil, !retryQueued, needsRetry else { return }
        retryQueued = true
        let v = version
        Task { @MainActor in
            await self.serial {
                self.retryQueued = false
                guard v == self.version, self.needsRetry, await self.readTop(version: v) else { return }
                self.publishTop()
            }
        }
    }

    private var needsRetry: Bool { stale || !topRead || untrusted }

    // MARK: Fetch

    /// MENUBAR_REQUEST with a path: that menu's items, from a read of less than a second ago made while
    /// the app was frontmost, or read now, only while the item at `path` still has `shownTitle`.
    /// Answered at once, with no Accessibility call, when not subscribed, locked, for the Apple menu or
    /// a path deeper than 8, another version, no target, an empty title, past 20 fetches a second, or
    /// while the app is stale.
    public func fetch(path rawPath: [Int], shownTitle: String, version asked: UInt32) async -> MirroredMenu {
        let arrived = clock()
        let path = MenuPath(indexes: rawPath)
        guard subscribed else { return refusal(.changed, path: rawPath) }
        if lockedNow() { return refusal(.locked, path: rawPath) }
        guard let path, asked == version, target != nil, !shownTitle.isEmpty else { return refusal(.changed, path: rawPath) }
        guard rate.allowFetch(now: arrived) else {
            if rate.ignoredLineDue(now: arrived) {
                log?("Menus ignored: more than \(RequestRate.fetchesPerSecond) requests a second.")
            }
            return refusal(.tooMany, path: rawPath)
        }
        if stale { return staleAnswer(path) }
        let g = generation
        return await serial { await self.serveFetch(path, shown: shownTitle, asked: asked, arrived: arrived, generation: g) }
    }

    private func serveFetch(_ path: MenuPath, shown: String, asked: UInt32, arrived: Double, generation g: Int) async -> MirroredMenu {
        // The session left before this fetch's turn: nobody to answer, so nothing is activated or read.
        guard subscribed, g == generation else { return refusal(.changed, path: path.indexes) }
        // A locked Mac reads no menu: this fetch came before the lock and waited its turn.
        if lockedNow() { return refusal(.locked, path: path.indexes) }
        guard asked == version, let t = target else { return refusal(.changed, path: path.indexes) }
        if stale { return staleAnswer(path) }
        // A read an active app's states came from answers any fetch, with no activation.
        if let e = cache.fresh(path.id, title: shown, now: clock(), frontmostNow: true) { return cached(e, path) }
        // Its Viewer has stopped waiting (it waited behind other requests): nothing is activated or read.
        let waited = clock() - arrived
        if RequestDeadline.expired(waited: waited, rttMs: roundTrip) { return refusal(.late(waited), path: path.indexes) }
        let v = version
        let frontmost = await prepare()
        guard v == version, target?.pid == t.pid else { return refusal(.changed, path: path.indexes) }
        // Locked while its app came forward: nothing kept answers, nothing is read.
        if lockedNow() { return refusal(.locked, path: path.indexes) }
        // Still not frontmost: a read now would return the last validation, an inactive app's too.
        if !frontmost, let e = cache.fresh(path.id, title: shown, now: clock(), frontmostNow: false) { return cached(e, path) }
        // Brought forward after a read made while it was not: AppKit validates the menu again only
        // once its second is over.
        let wait = frontmost ? cache.wait(path.id, now: clock()) : 0
        if wait > 0 {
            await sleep(wait)
            guard v == version, target?.pid == t.pid else { return refusal(.changed, path: path.indexes) }
        }
        // The activation and the wait can take a second and a half: the same checks again, now.
        guard subscribed, g == generation else { return refusal(.changed, path: path.indexes) }
        if lockedNow() { return refusal(.locked, path: path.indexes) }
        let waitedNow = clock() - arrived
        if RequestDeadline.expired(waited: waitedNow, rttMs: roundTrip) { return refusal(.late(waitedNow), path: path.indexes) }
        // The top level again, then the menu: a top level that changed meanwhile moves the version, and
        // this answer then says so (the menu is not read). Within a second of the last read of the top
        // level, with other requests waiting, or with no time for a top-level read and a whole menu
        // before the answer must go out, only the menu: a sweep across the bar reads the top level once,
        // and the titles checked keep a menu read without it right.
        let onePart = path.indexes.count == 1
        let until = arrived + RequestDeadline.answerBy(rttMs: roundTrip)
        let now = clock()
        let readTopNow = !topRead || (onePart && topElements[path.indexes[0]] == nil)
            || (now - topReadAt >= MenuCache.lifetime && queued <= 1
                && until - now > Double(MenuLimits.openTimeout) + MenuLimits.readBudget)
        let expected: TopLevel? = topRead ? topLevel : nil      // nothing to compare with before a first read
        var opener = onePart ? topElements[path.indexes[0]] : elements[path]?.element
        let ancestors = ancestorTitles(path)
        var topResult: Result<MenuTopRead, MenuReadFailure>? = nil
        var menuResult: Result<MenuItemsRead, MenuReadFailure>? = nil
        let epoch = cacheEpoch
        if readTopNow {
            let read = await reader.topLevel(pid: t.pid)
            topResult = read
            if case .success(let got) = read, expected == nil || Self.level(of: got.reads) == expected,
               v == version, target?.pid == t.pid {
                if onePart { opener = got.reads.first { $0.index == path.indexes[0] }?.element }
                menuResult = await reader.items(pid: t.pid, opener: opener, path: path, shown: shown, ancestors: ancestors, until: until)
            }
        } else {
            menuResult = await reader.items(pid: t.pid, opener: opener, path: path, shown: shown, ancestors: ancestors, until: until)
        }
        guard v == version, target?.pid == t.pid else { return refusal(.changed, path: path.indexes) }
        // Locked while it read: what it read is neither sent, nor kept, nor applied.
        if lockedNow() { return refusal(.locked, path: path.indexes) }
        if let topResult { applyTop(topResult, target: t) }
        // What that read found goes to the subscriber first: a changed top level (a new version), the
        // app gone or not answering, or a top level read here for the first time in this version. An
        // unchanged one sends nothing.
        publishTop()
        guard v == version, target?.pid == t.pid else {
            return refusal(target == nil ? .gone : .changed, path: path.indexes, app: t.app)
        }
        if stale { return staleAnswer(path) }
        guard let menuResult else {
            if case .failure(.notTrusted)? = topResult { return refusal(.notTrusted, path: path.indexes) }
            return refusal(.changed, path: path.indexes)
        }
        switch menuResult {
        case .success(let menu):
            counters.menuReads += 1
            var items: [MirroredMenuItem] = []
            var found: [(index: Int, title: String, submenu: Bool)] = []
            for read in menu.reads {
                guard let childPath = path.child(read.index), let item = MenuFormat.item(read.item, index: read.index) else { continue }
                items.append(item)
                guard !item.separator else { continue }
                found.append((read.index, item.title, item.submenu))
                if elements.count < MenuLimits.maxKept || elements[childPath] != nil {
                    elements[childPath] = Kept(element: read.element, title: item.title)
                }
            }
            // A submenu read before in this version at a place this read covers, and not there now:
            // the app changed this menu in place, and the paths below it may name other items now.
            guard submenus.read(menu: path.id, found: found, examined: menu.total - menu.unread) else {
                treeChanged()
                return refusal(.changed, path: path.indexes)
            }
            let more = max(0, menu.unread)
            // Kept only when no lock, target change or press dropped the cache while it read.
            if epoch == cacheEpoch {
                cache.store(path.id, MenuCache.Entry(title: shown, items: items, more: more, at: clock(), appWasFrontmost: frontmost))
            }
            return menuAnswer(path, items: items, more: more)
        case .failure(.notShown(let found)):
            // Not the menu the Viewer opened. One of the bar's: the top level is read again now, which
            // moves the version if it changed. A submenu read under another title in this version: the
            // tree changed.
            if onePart {
                if await readTop(version: v) { publishTop() }
            } else if let recorded = submenus.title(of: path.id), recorded != found {
                treeChanged()
            }
            return refusal(.changed, path: path.indexes)
        case .failure(.moved):
            treeChanged()
            return refusal(.changed, path: path.indexes)
        case .failure(.late):
            // Its time ran out on the way (the top level read first took it): nothing was read.
            return refusal(.late(clock() - arrived), path: path.indexes)
        case .failure(.notAnswering):
            counters.axTimeouts += 1
            becomeStale(t)
            publishTop()
            return staleAnswer(path)
        case .failure(.gone):
            targetGone()
            publishTop()
            return refusal(.gone, path: path.indexes, app: t.app)
        case .failure(.notTrusted):
            return refusal(.notTrusted, path: path.indexes)
        case .failure(.noMenuBar), .failure(.failed):
            return refusal(.changed, path: path.indexes)
        }
    }

    // MARK: Press

    /// MENUBAR_INVOKE: press one item. Refused before any Accessibility call, in this order: not
    /// subscribed (changed); locked; another version or app (changed, or gone when the app quit); the
    /// Apple menu, one of the bar's menus or a path deeper than 8 (changed); an empty title (changed);
    /// the app stale (notAnswering); past 4 presses a second (tooMany); its turn come past its Viewer's
    /// wait (late). After its app came forward, and again by the reader once the item is found, right
    /// before AXPress: the session, the lock, the target and the capture's app, the version, the wait and
    /// the session's own word (`canCommit`), any of which refuses it unpressed. Then the reader's
    /// PressDecision: the title shown, a leaf, enabled. Logged whatever the outcome, with the Host's own
    /// titles (the Viewer's are never logged).
    public func press(path rawPath: [Int], shownTitle: String, version asked: UInt32, appPID: Int32) async -> PressAnswer {
        let arrived = clock()
        let path = MenuPath(indexes: rawPath)
        let shownID = path?.id ?? rawPath.map(String.init).joined(separator: ".")
        guard subscribed else { return refusePress(.changed, what: shownID) }
        if lockedNow() { return refusePress(.locked, what: shownID) }
        guard asked == version else { return refusePress(.changed, what: shownID) }
        guard let t = target else { return refusePress(.gone, what: shownID) }
        guard appPID == t.pid else { return refusePress(.changed, what: shownID) }
        // The Apple menu (index 0), a path deeper than 8, and one of the bar's menus (AXPress there would
        // open it on the Mac, which then sits in menu tracking): refused before anything is read.
        guard let path, path.indexes.count >= 2, !shownTitle.isEmpty else { return refusePress(.changed, what: shownID) }
        if stale { return refusePress(.notAnswering, what: logPath(path, app: t.app)) }
        guard rate.allowPress(now: arrived) else {
            if rate.ignoredLineDue(now: arrived) {
                log?("Menus ignored: more than \(RequestRate.pressesPerSecond) choices a second.")
            }
            return refusePress(.tooMany, what: logPath(path, app: t.app))
        }
        let g = generation
        return await serial { await self.servePress(path, shownTitle: shownTitle, asked: asked, appPID: appPID, arrived: arrived, generation: g) }
    }

    private func servePress(_ path: MenuPath, shownTitle: String, asked: UInt32, appPID: Int32, arrived: Double,
                            generation g: Int) async -> PressAnswer {
        // The session left: a press it made before that is not made after it, nor its app brought forward.
        guard subscribed, g == generation else { return refusePress(.changed, what: path.id) }
        if lockedNow() { return refusePress(.locked, what: path.id) }
        guard asked == version, let t = target, t.pid == appPID else {
            return refusePress(target == nil ? .gone : .changed, what: path.id)
        }
        if stale { return refusePress(.notAnswering, what: logPath(path, app: t.app)) }
        // A Viewer never gives up on a press: one whose turn came this late is refused, not made
        // seconds after it was chosen.
        let waited = clock() - arrived
        if RequestDeadline.expired(waited: waited, rttMs: roundTrip) { return refusePress(.late(waited), what: logPath(path, app: t.app)) }
        let v = version
        _ = await prepare()
        // Everything again now that its app came forward (locked, left, replaced meanwhile), then once more
        // by the reader right before AXPress, once the item is found.
        let element = elements[path]?.element
        let ancestors = ancestorTitles(path)
        if let why = commitRefusal(target: t, version: v, generation: g, arrived: arrived) {
            return refusePress(why, what: logPath(path, app: t.app))
        }
        let result = await reader.press(pid: t.pid, element: element, path: path, shownTitle: shownTitle, ancestors: ancestors,
                                        commit: { [self] in commitRefusal(target: t, version: v, generation: g, arrived: arrived) })
        // A press can change any state.
        invalidateCache()
        let what = logPath(path, app: t.app, last: result.foundTitle)
        switch result.outcome {
        case .pressed:
            counters.presses += 1
            log?("Menu: \(what)")
            return PressAnswer(version: version, outcome: .pressed)
        case .pressedNoAnswer:
            counters.presses += 1
            counters.axTimeouts += 1
            log?("Menu: \(what) (\(label(t.app)) did not answer within \(Self.seconds(MenuLimits.openTimeout)) s; a dialog may be open)")
            return PressAnswer(version: version, outcome: .pressedNoAnswer)
        case .moved:
            // Found again by its path, a menu on the way was not the one read there: the tree changed.
            let answer = refusePress(.changed, what: what)
            if v == version, target?.pid == t.pid { treeChanged() }
            return answer
        case .withheld(let why):
            // Found, but refused right before AXPress: nothing was pressed.
            return refusePress(why, what: what, app: t.app)
        case .refused(let why):
            if why == .notAnswering { counters.axTimeouts += 1 }
            let answer = refusePress(why, what: what, app: t.app)
            if why == .gone, target?.pid == t.pid { targetGone(); publishTop() }
            if why == .notAnswering, target?.pid == t.pid, !stale { becomeStale(t); publishTop() }
            return answer
        }
    }

    /// Why a press served for `t` in version `v` may not be made now, nil when it may: the session left
    /// (changed); the Mac locked; the app gone, or the target, the version or the capture's app moved
    /// (changed); the app shown as not answering; its Viewer's wait over (late); the session's own word
    /// (`canCommit`). Asked after its app came forward and again right before AXPress.
    private func commitRefusal(target t: Target, version v: UInt32, generation g: Int, arrived: Double) -> MenuRefusal? {
        guard subscribed, g == generation else { return .changed }
        if lockedNow() { return .locked }
        guard let now = target else { return .gone }
        guard v == version, now == t, currentTarget()?.pid == t.pid else { return .changed }
        if stale { return .notAnswering }
        let waited = clock() - arrived
        if RequestDeadline.expired(waited: waited, rttMs: roundTrip) { return .late(waited) }
        return canCommit()
    }

    /// The titles of the menus on the way to `path` (every part but the last), as read in this
    /// version: the top level's for the first, the submenus' record for the rest. A walk from the bar
    /// must meet each of them. Nil when one is not known: nothing read there in this version.
    private func ancestorTitles(_ path: MenuPath) -> [String]? {
        var titles: [String] = []
        for p in path.lineage.dropLast() {
            let title = p.indexes.count == 1 ? top.first { $0.index == p.indexes[0] }?.title : submenus.title(of: p.id)
            guard let title else { return nil }
            titles.append(title)
        }
        return titles
    }

    // MARK: The top level

    /// Reads the target's bar for version `v` and applies it. False when the read was not made or was
    /// dropped (the Mac locked, or the version or the target moved meanwhile).
    private func readTop(version v: UInt32) async -> Bool {
        guard v == version, let t = target, !lockedNow() else { return false }
        let result = await reader.topLevel(pid: t.pid)
        guard v == version, target?.pid == t.pid, !lockedNow() else { return false }
        applyTop(result, target: t)
        return true
    }

    /// What a read of the bar found: the top level of this version, a changed top level (the version
    /// moves), the app not answering (stale), gone (no target), or no menus.
    private func applyTop(_ result: Result<MenuTopRead, MenuReadFailure>, target t: Target) {
        switch result {
        case .success(let got):
            counters.topReads += 1
            if stale { log?("Menus of \(label(t.app)) answering again.") }
            setTop(Self.level(of: got.reads), got.reads.compactMap { MenuFormat.topItem($0.item, index: $0.index) }, note: nil)
            topReadAt = clock()
            topElements = Dictionary(got.reads.map { ($0.index, $0.element) }, uniquingKeysWith: { first, _ in first })
            untrusted = false
        case .failure(.notAnswering):
            counters.axTimeouts += 1
            becomeStale(t)
        case .failure(.gone):
            targetGone()
        case .failure(.notTrusted):
            setTop(TopLevel(titles: [], enabled: []), [], note: MenuRefusal.noAccessNote)
            untrusted = true
        case .failure(.noMenuBar):
            setTop(TopLevel(titles: [], enabled: []), [], note: nil)
            untrusted = false
        case .failure(.failed), .failure(.notShown), .failure(.moved), .failure(.late):
            // A passing error: what was read stays. A top level never read stays unread, so nothing is
            // pushed for it (never an empty one in between), and each poll reads again.
            break
        }
    }

    /// A top level as read: when this version already had one and it differs (titles, count, enabled
    /// flags, or menus where there were none), the version moves first.
    private func setTop(_ level: TopLevel, _ items: [MirroredMenuItem], note newNote: String?) {
        if topRead, level != topLevel { newVersion() }
        stale = false
        note = newNote
        topLevel = level
        topRead = true
        top = items
    }

    private static func level(of reads: [MenuRead]) -> TopLevel {
        TopLevel(titles: reads.map { MenuFormat.displayTitle(title: $0.item.title, description: nil) },
                 enabled: reads.map { $0.item.enabled != false })
    }

    private func becomeStale(_ t: Target) {
        guard !stale else { return }
        stale = true
        note = MenuRefusal.notRespondingNote(label(t.app))
        log?("Menus of \(label(t.app)) not answering; shown as unavailable until it answers.")
    }

    private func targetGone() {
        target = nil
        newVersion()
    }

    /// A read found the tree changed under this version below the top level (`SubmenuRecord`): the
    /// version moves, what was read in the old one goes, and the same top level goes out again with the
    /// new version, so every older path is refused and the Viewer's open menus say so.
    private func treeChanged() {
        version &+= 1
        invalidateCache()
        elements = [:]
        submenus.clear()
        publishTop()
    }

    private func newVersion() {
        version &+= 1
        invalidateCache()
        elements = [:]
        submenus.clear()
        topElements = [:]
        topReadAt = -.infinity
        top = []
        topRead = false
        topLevel = nil
        stale = false
        note = nil
        untrusted = false
    }

    /// The top level as the subscriber is sent it now.
    private func topMessage() -> MirroredMenu {
        guard let t = target else { return MirroredMenu(kind: .top, version: version, status: .noMenus) }
        let status: MenuStatus = stale ? .notAnswering : untrusted ? .notTrusted : top.isEmpty ? .noMenus : .ok
        return MirroredMenu(kind: .top, version: version, appPID: t.pid,
                            app: MenuText.bounded(t.app, maxBytes: MenuFormat.appBytes, limit: MenuText.labelLimit),
                            bundleID: MenuText.bounded(t.bundleID ?? "", maxBytes: MenuFormat.bundleIDBytes, limit: 128),
                            items: top, status: status, stale: stale, note: bounded(note ?? ""))
    }

    /// The top level to the subscriber when it differs from the last one sent: no menus for no target,
    /// else only once this version's top level has been read or the app was found not answering. A top
    /// level whose read failed is never sent empty in its place.
    private func publishTop() {
        guard subscribed, target == nil || topRead || stale else { return }
        let m = topMessage()
        guard m != lastSent else { return }
        lastSent = m
        onTopLevel?(m)
    }

    // MARK: Answers

    private func menuAnswer(_ path: MenuPath, items: [MirroredMenuItem], more: Int) -> MirroredMenu {
        MirroredMenu(kind: .menu, version: version, appPID: target?.pid ?? 0, path: path.indexes, items: items, more: more)
    }

    private func cached(_ e: MenuCache.Entry, _ path: MenuPath) -> MirroredMenu {
        counters.cached += 1
        return menuAnswer(path, items: e.items, more: e.more)
    }

    private func staleAnswer(_ path: MenuPath) -> MirroredMenu {
        MirroredMenu(kind: .menu, version: version, appPID: target?.pid ?? 0, path: path.indexes, status: .notAnswering,
                     stale: true, note: bounded(note ?? MenuRefusal.notRespondingNote(label(target?.app ?? ""))))
    }

    private func refusal(_ why: MenuRefusal, path: [Int], app: String? = nil) -> MirroredMenu {
        counters.refused += 1
        return MirroredMenu(kind: .menu, version: version, appPID: target?.pid ?? 0, path: path, status: why.status,
                            note: bounded(why.note(app: label(app ?? target?.app ?? ""))))
    }

    private func refusePress(_ why: MenuRefusal, what: String, app: String? = nil) -> PressAnswer {
        counters.refused += 1
        let app = label(app ?? target?.app ?? "")
        log?("Menu refused: \(what): \(why.logReason(app: app))")
        return PressAnswer(version: version, outcome: why.outcome, note: bounded(why.note(app: app)))
    }

    // MARK: Helpers

    /// "menufixture › Probe › Set Label A" from the Host's own titles, else the path's id. `last`: the
    /// title an item found again by its path had there, which stands for it.
    private func logPath(_ path: MenuPath, app: String, last: String? = nil) -> String {
        let lineage = path.lineage
        let titles: [String?] = lineage.enumerated().map { i, p in
            if i == lineage.count - 1, let last { return last }
            return p.indexes.count == 1 ? top.first { $0.index == p.indexes[0] }?.title : elements[p]?.title
        }
        return MenuLog.path(app: app, titles: titles) ?? path.id
    }

    private func label(_ app: String) -> String { MenuText.label(app) }
    private func bounded(_ text: String) -> String { MenuText.bounded(text, maxBytes: MenuFormat.noteBytes) }
    private static func seconds(_ s: Float) -> String { String(format: "%.1f", Double(s)) }

    /// One request after the other, in arrival order (see the class comment), each one's answer
    /// returned to its caller.
    private func serial<T: Sendable>(_ op: @escaping @MainActor () async -> T) async -> T {
        let previous = chain
        queued += 1
        let task = Task { @MainActor () -> T in
            await previous?.value
            let result = await op()
            self.queued -= 1
            return result
        }
        chain = Task { @MainActor in _ = await task.value }
        return await task.value
    }
}
