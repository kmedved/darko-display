// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/MenuReader.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: the reads and the press are the MenuReading protocol (async, so a fake reader stands in for tests), whose value types (MenuRead, MenuTopRead, MenuItemsRead, MenuReadFailure, MenuPressRead, the opaque MenuElement) build on every platform; the live AXMenuReader is wrapped in #if os(macOS), runs every Accessibility call on its own queue and resumes the caller through a continuation; a press finds its item on that queue, then asks the mirror's last word (`commit`, on the main actor) right before AXPress, which goes back to the queue (a refusal comes back `.withheld`, unpressed); each element gets its own messaging timeout, 0.25 s before an attribute read and 1.0 s before a menu's first children read and AXPress (Sill set 1.0 s for every call), and a timeout is judged against the one in force; the read budget, the caps and the clock (MenuClock, mach uptime, in place of CFAbsoluteTime) come from MenuLimits; WindowSizer.axErrorName is the reader's own axErrorName.
// SPDX-License-Identifier: Apache-2.0

import Foundation
#if os(macOS)
import ApplicationServices
import Darwin
#endif

/// The mirror's clock: mach uptime in seconds (a Mac's sleep does not count). The reader's `until`
/// is on it too.
public enum MenuClock {
    public static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
}

/// An element the reader handed out (Accessibility's AXUIElement in the live reader, anything in a
/// fake one), which the mirror keeps for presses and for opening its submenu. Opaque to the mirror.
public struct MenuElement: @unchecked Sendable {
    public let object: AnyObject
    public init(_ object: AnyObject) { self.object = object }
}

/// One item (or one of the bar's menus) as read, with its index among its menu's children and its
/// element.
public struct MenuRead: Sendable {
    public let item: RawMenuItem
    public let index: Int
    public let element: MenuElement
    public init(item: RawMenuItem, index: Int, element: MenuElement) {
        self.item = item; self.index = index; self.element = element
    }
}

/// The bar's menus but the Apple menu, at most `MenuLimits.maxMenus`.
public struct MenuTopRead: Sendable {
    public let reads: [MenuRead]
    public let ms: Double
    public init(reads: [MenuRead], ms: Double = 0) { self.reads = reads; self.ms = ms }
}

/// One menu's items as read.
public struct MenuItemsRead: Sendable {
    public let reads: [MenuRead]
    /// All the menu's children.
    public let total: Int
    /// The children not read: past `MenuLimits.maxItems`, or left when the read budget ran out. The
    /// Viewer is told how many more the Mac has.
    public let unread: Int
    public let ms: Double
    public init(reads: [MenuRead], total: Int, unread: Int = 0, ms: Double = 0) {
        self.reads = reads; self.total = total; self.unread = unread; self.ms = ms
    }
}

public enum MenuReadFailure: Error, Equatable, Sendable {
    /// AXIsProcessTrusted() false, or .apiDisabled.
    case notTrusted
    /// No AXMenuBar (a background-only app).
    case noMenuBar
    /// The process exited.
    case gone
    /// .cannotComplete after at least 0.9 × the timeout in force.
    case notAnswering
    /// Any other error, by name, or a path that names nothing.
    case failed(String)
    /// The item at the path is not the one the Viewer was shown there: its title now is `found` (""
    /// for none). Nothing below it was read.
    case notShown(found: String)
    /// On the way from the bar to the path, a menu is not the one read there in this version (another
    /// title, gone, or no menu any more): the app changed the tree in place.
    case moved
    /// The read would end after `until`: its answer could not reach the Viewer in time.
    case late

    /// What a press refused for this failure says.
    public var refusal: MenuRefusal {
        switch self {
        case .notTrusted: .notTrusted
        case .noMenuBar, .notShown, .moved: .changed
        case .late: .tooMany
        case .gone: .gone
        case .notAnswering: .notAnswering
        case .failed(let name): .failed(name)
        }
    }
}

public struct MenuPressRead: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case pressed
        /// AXPress ran into the timeout: the action is running, often a modal dialog.
        case pressedNoAnswer
        case refused(MenuRefusal)
        /// Found again by its path, a menu on the way was not the one read there in this version.
        case moved
        /// Found, and as `PressDecision` would press it, but the mirror's last word right before AXPress
        /// (`commit`) refused it: nothing was pressed.
        case withheld(MenuRefusal)
    }
    public let outcome: Outcome
    /// The item's title as read at its path, when it was found again that way.
    public let foundTitle: String?
    public init(outcome: Outcome, foundTitle: String? = nil) { self.outcome = outcome; self.foundTitle = foundTitle }
}

/// Accessibility reads and presses of one app's menu bar. Every call may block (an app's answer can
/// take a second, a hung app the whole timeout), so the live reader makes them on a queue of its own,
/// never on the main actor; the mirror awaits them one at a time.
public protocol MenuReading: AnyObject, Sendable {
    /// The bar's menus but the Apple menu (index 0, never read), at most `MenuLimits.maxMenus`.
    func topLevel(pid: Int32) async -> Result<MenuTopRead, MenuReadFailure>

    /// The items of the menu at `path`, only while the item that opens it has the title the Viewer
    /// showed (`shown`). `opener` is that item as kept from an earlier read (its bar item, from the
    /// last top-level read, for one of the bar's menus); without it, or when it no longer answers, the
    /// path is walked from the bar, each menu on the way checked against `ancestors` (the titles read
    /// there in this version; nil: none known, and no walk: `.moved`). Nothing past `until`
    /// (`MenuClock`): `.late`.
    func items(pid: Int32, opener: MenuElement?, path: MenuPath, shown: String, ancestors: [String]?,
               until: Double) async -> Result<MenuItemsRead, MenuReadFailure>

    /// AXPress on the kept element, or, when it no longer answers, on the item at `path` found again
    /// with `ancestors` checked on the way; either only as `PressDecision` decides (the title shown, a
    /// leaf, enabled), and only when `commit`, asked once the item is found and right before AXPress
    /// (finding it can take a while), answers nil; its refusal comes back `.withheld`, unpressed.
    func press(pid: Int32, element: MenuElement?, path: MenuPath, shownTitle: String, ancestors: [String]?,
               commit: @escaping @MainActor @Sendable () -> MenuRefusal?) async -> MenuPressRead
}

#if os(macOS)
/// The live reader: Accessibility on `queue` (Sill's MenuReader). The reads, as Sill's probe measured
/// them (2026-09-25): the bar's items are `kAXMenuBarAttribute`'s children, the first the Apple menu
/// (13 of 13 apps), each with one AXMenu child whose children are the items; hidden items are left
/// out. Reading a menu's children makes the app validate it (`menuNeedsUpdate:`, `menuWillOpen:`,
/// `validateMenuItem:` for each item, `menuDidClose:`), throttled by AppKit to about once a second per
/// menu. A missing attribute comes back from `AXUIElementCopyMultipleAttributeValues` as an AXValue
/// holding an AX error, read here as nil (nil title: missing; "" title: a separator's). Never read: the
/// Apple menu (the bar's child 0) and the menu-bar extras (`kAXExtrasMenuBarAttribute` is never asked
/// for). Every element touched gets its timeout before its call (a local call, no IPC); the
/// process-wide default is never changed, as it would change the Host's input injector's and per-window
/// Aa's too.
public final class AXMenuReader: MenuReading, @unchecked Sendable {
    private let queue = DispatchQueue(label: "darko.menus", qos: .userInitiated)

    public init() {}

    /// The element boxed for the mirror.
    private final class Box {
        let element: AXUIElement
        init(_ element: AXUIElement) { self.element = element }
    }

    private static func wrap(_ e: AXUIElement) -> MenuElement { MenuElement(Box(e)) }
    private static func unwrap(_ e: MenuElement?) -> AXUIElement? { (e?.object as? Box)?.element }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
            queue.async { c.resume(returning: work()) }
        }
    }

    // MARK: MenuReading

    public func topLevel(pid: Int32) async -> Result<MenuTopRead, MenuReadFailure> {
        await onQueue { [self] in readTop(pid: pid) }
    }

    public func items(pid: Int32, opener: MenuElement?, path: MenuPath, shown: String, ancestors: [String]?,
                      until: Double) async -> Result<MenuItemsRead, MenuReadFailure> {
        await onQueue { [self] in readItems(pid: pid, of: Self.unwrap(opener), path: path, shown: shown, ancestors: ancestors, until: until) }
    }

    public func press(pid: Int32, element: MenuElement?, path: MenuPath, shownTitle: String, ancestors: [String]?,
                      commit: @escaping @MainActor @Sendable () -> MenuRefusal?) async -> MenuPressRead {
        let found = await onQueue { [self] in
            findForPress(pid: pid, element: Self.unwrap(element), path: path, shownTitle: shownTitle, ancestors: ancestors)
        }
        switch found {
        case .answer(let read):
            return read
        case .press(let target, let foundTitle):
            // The mirror's last word, now that the item is found, right before AXPress.
            if let why = await commit() { return MenuPressRead(outcome: .withheld(why), foundTitle: foundTitle) }
            return await onQueue { [self] in pressNow(pid: pid, target: target, foundTitle: foundTitle) }
        }
    }

    // MARK: The bar

    /// [AXTitle, AXEnabled] of each of the bar's menus but the Apple menu, at most `maxMenus`.
    private func readTop(pid: pid_t) -> Result<MenuTopRead, MenuReadFailure> {
        dispatchPrecondition(condition: .onQueue(queue))
        guard AXIsProcessTrusted() else { return .failure(.notTrusted) }
        let started = MenuClock.now()
        let bar: AXUIElement
        switch menuBar(pid: pid) {
        case .success(let b): bar = b
        case .failure(let f): return .failure(f)
        }
        let children: [AXUIElement]
        switch self.children(of: bar, pid: pid, timeout: MenuLimits.attributeTimeout) {
        case .success(let c): children = c
        case .failure(let f): return .failure(f)
        }
        var reads: [MenuRead] = []
        for (i, child) in children.enumerated() where i >= 1 && i <= MenuLimits.maxMenus {
            switch values(of: child, [kAXTitleAttribute, kAXEnabledAttribute], pid: pid) {
            case .success(let v):
                reads.append(MenuRead(item: RawMenuItem(title: v[0] as? String, enabled: v[1] as? Bool), index: i,
                                      element: Self.wrap(child)))
            case .failure(let f):
                return .failure(f)
            }
        }
        return .success(MenuTopRead(reads: reads, ms: ms(since: started)))
    }

    // MARK: One menu

    private static let itemAttributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute,
                                         "AXMenuItemMarkChar", "AXMenuItemCmdChar", "AXMenuItemCmdModifiers",
                                         "AXMenuItemCmdVirtualKey", "AXMenuItemCmdGlyph", kAXChildrenAttribute]

    /// The item's title and children come in one call, so a menu that is not the one shown is never
    /// opened (read) and validated. Then one `AXUIElementCopyMultipleAttributeValues` per item, no
    /// action names (every AXMenuItem has AXPress), and one more AXRole read of a titled item's first
    /// child. At most `maxItems`, and no more once `readBudget` has passed since the call began, or once
    /// an item as slow as the slowest so far would end past `until`; nothing at all past `until`.
    private func readItems(pid: pid_t, of parent: AXUIElement?, path: MenuPath, shown: String, ancestors: [String]?,
                           until: Double) -> Result<MenuItemsRead, MenuReadFailure> {
        dispatchPrecondition(condition: .onQueue(queue))
        guard AXIsProcessTrusted() else { return .failure(.notTrusted) }
        let started = MenuClock.now()
        guard started < until else { return .failure(.late) }
        var opener: ItemNow? = nil
        if let parent {
            switch itemNow(parent, pid: pid) {
            case .success(let n): opener = n
            case .failure(.failed): opener = nil          // no longer answering as it was (rebuilt): walk the path
            case .failure(let f): return .failure(f)
            }
        }
        if opener == nil {
            guard let ancestors else { return .failure(.moved) }   // nothing read on the way in this version
            switch walk(pid: pid, to: path, ancestors: ancestors) {
            case .success(let e):
                switch itemNow(e, pid: pid) {
                case .success(let n): opener = n
                case .failure(let f): return .failure(f)
                }
            case .failure(let f): return .failure(f)
            }
        }
        guard let opener, ShownTitle.matches(now: opener.title, shown: shown) else {
            return .failure(.notShown(found: opener?.title ?? ""))
        }
        let kids: [AXUIElement]
        switch menuItems(among: opener.children, pid: pid) {
        case .success(let k): kids = k
        case .failure(.failed): return .failure(.moved)       // the item shown there opens no menu now
        case .failure(let f): return .failure(f)
        }
        var reads: [MenuRead] = []
        var examined = 0
        // The slowest item so far: the read stops before one as slow would end past `until`.
        var slowest = 0.0
        for (i, item) in kids.prefix(MenuLimits.maxItems).enumerated() {
            let itemStarted = MenuClock.now()
            switch read(item, index: i, pid: pid) {
            case .failure(let f): return .failure(f)
            case .success(let r): if let r { reads.append(r) }       // nil: not an AXMenuItem (its index still counts)
            }
            examined = i + 1
            let now = MenuClock.now()
            slowest = max(slowest, now - itemStarted)
            if now - started >= MenuLimits.readBudget || now + slowest >= until { break }
        }
        return .success(MenuItemsRead(reads: reads, total: kids.count, unread: kids.count - examined, ms: ms(since: started)))
    }

    /// One child of a menu, or nil when it is not an AXMenuItem (a menu lists only items; a custom view
    /// such as Finder's Tags has another role).
    private func read(_ item: AXUIElement, index i: Int, pid: pid_t) -> Result<MenuRead?, MenuReadFailure> {
        let v: [CFTypeRef?]
        switch values(of: item, Self.itemAttributes, pid: pid) {
        case .success(let got): v = got
        case .failure(let f): return .failure(f)
        }
        guard (v[0] as? String) == kAXMenuItemRole else { return .success(nil) }
        let children = (v[9] as? [AXUIElement]) ?? []
        var raw = RawMenuItem(title: v[1] as? String, description: v[2] as? String, enabled: v[3] as? Bool,
                              mark: v[4] as? String, char: v[5] as? String, modifiers: (v[6] as? NSNumber)?.intValue,
                              virtualKey: (v[7] as? NSNumber)?.intValue, glyph: (v[8] as? NSNumber)?.intValue,
                              childCount: children.count)
        if let first = children.first, !MenuFormat.displayTitle(title: raw.title, description: raw.description).isEmpty {
            switch value(of: first, kAXRoleAttribute, pid: pid, timeout: MenuLimits.attributeTimeout) {
            case .success(let role): raw.firstChildRole = role as? String
            case .failure(let f): return .failure(f)
            }
        }
        return .success(MenuRead(item: raw, index: i, element: Self.wrap(item)))
    }

    // MARK: Pressing

    /// The item a press found, as `PressDecision` would press it, or its answer without a press.
    private enum Found: Sendable {
        case answer(MenuPressRead)
        case press(MenuElement, foundTitle: String?)
    }

    /// AppKit's item elements are positional: after an app replaced the items inside the same NSMenu,
    /// a kept element answers for whatever item is at its place now, and the title decides. A path of
    /// one part is one of the bar's menus: never pressed.
    private func findForPress(pid: pid_t, element: AXUIElement?, path: MenuPath, shownTitle: String, ancestors: [String]?) -> Found {
        dispatchPrecondition(condition: .onQueue(queue))
        guard AXIsProcessTrusted() else { return .answer(MenuPressRead(outcome: .refused(.notTrusted))) }
        guard path.indexes.count >= 2 else { return .answer(MenuPressRead(outcome: .refused(.changed))) }
        var target: AXUIElement? = nil
        var elementValid = false
        var now: ItemNow? = nil
        var found: String? = nil
        if let element {
            switch itemNow(element, pid: pid) {
            case .success(let n): target = element; elementValid = true; now = n
            case .failure(.failed): break                           // no longer answering (rebuilt): found again below
            case .failure(let f): return .answer(MenuPressRead(outcome: .refused(f.refusal)))
            }
        }
        if !elementValid {
            guard let ancestors else { return .answer(MenuPressRead(outcome: .refused(.changed))) }
            switch walk(pid: pid, to: path, ancestors: ancestors) {
            case .success(let e):
                switch itemNow(e, pid: pid) {
                case .success(let n): target = e; now = n; found = n.title
                case .failure(.failed): break
                case .failure(let f): return .answer(MenuPressRead(outcome: .refused(f.refusal)))
                }
            case .failure(.moved): return .answer(MenuPressRead(outcome: .moved))
            case .failure(.failed): break                           // nothing at that path now
            case .failure(let f): return .answer(MenuPressRead(outcome: .refused(f.refusal)))
            }
        }
        switch PressDecision.decide(elementValid: elementValid, current: now?.title, shown: shownTitle, enabled: now?.enabled,
                                    hasChildren: !(now?.children.isEmpty ?? true)) {
        case .refuse(let why):
            return .answer(MenuPressRead(outcome: .refused(why), foundTitle: found))
        case .press, .pressFound:
            guard let target else { return .answer(MenuPressRead(outcome: .refused(.changed), foundTitle: found)) }
            return .press(Self.wrap(target), foundTitle: found)
        }
    }

    /// AXPress on the item found. An AppKit app answers it before it runs the action (Sill's fixture:
    /// 2–3 ms); one that answers only after holds this queue until the timeout, which counts as pressed.
    private func pressNow(pid: pid_t, target element: MenuElement, foundTitle found: String?) -> MenuPressRead {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let target = Self.unwrap(element) else { return MenuPressRead(outcome: .refused(.changed), foundTitle: found) }
        AXUIElementSetMessagingTimeout(target, MenuLimits.openTimeout)
        let started = MenuClock.now()
        let e = AXUIElementPerformAction(target, kAXPressAction as CFString)
        if e == .success { return MenuPressRead(outcome: .pressed, foundTitle: found) }
        if e == .cannotComplete, MenuClock.now() - started >= Double(MenuLimits.openTimeout) * 0.9 {
            return MenuPressRead(outcome: .pressedNoAnswer, foundTitle: found)
        }
        return MenuPressRead(outcome: .refused(failure(e, started: started, pid: pid, timeout: MenuLimits.openTimeout).refusal),
                             foundTitle: found)
    }

    /// An item as it is now: its title as a Viewer is shown it, its enabled flag, and its children (a
    /// submenu's AXMenu, or a custom view's).
    private struct ItemNow {
        let title: String
        let enabled: Bool?
        let children: [AXUIElement]
    }

    /// [AXTitle, AXDescription, AXEnabled, AXChildren] of one item, in one call. Fresh within a
    /// second: the read validates the item's menu.
    private func itemNow(_ element: AXUIElement, pid: pid_t) -> Result<ItemNow, MenuReadFailure> {
        switch values(of: element, [kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXChildrenAttribute], pid: pid) {
        case .success(let v):
            return .success(ItemNow(title: MenuFormat.displayTitle(title: v[0] as? String, description: v[1] as? String),
                                    enabled: v[2] as? Bool, children: (v[3] as? [AXUIElement]) ?? []))
        case .failure(let f):
            return .failure(f)
        }
    }

    // MARK: Accessibility, typed

    private func menuBar(pid: pid_t) -> Result<AXUIElement, MenuReadFailure> {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, MenuLimits.attributeTimeout)
        let started = MenuClock.now()
        var value: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &value)
        if e == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            return .success(unsafeDowncast(value, to: AXUIElement.self))
        }
        if e == .success || e == .noValue || e == .attributeUnsupported {
            return .failure(Self.alive(pid) ? .noMenuBar : .gone)
        }
        return .failure(failure(e, started: started, pid: pid, timeout: MenuLimits.attributeTimeout))
    }

    /// The menu among an item's children (the first AXMenu), and that menu's children: the first read
    /// of them makes the app validate the menu, so it gets `openTimeout`. `.failed` when the item has
    /// no menu.
    private func menuItems(among children: [AXUIElement], pid: pid_t) -> Result<[AXUIElement], MenuReadFailure> {
        for kid in children {
            switch value(of: kid, kAXRoleAttribute, pid: pid, timeout: MenuLimits.attributeTimeout) {
            case .success(let role) where (role as? String) == kAXMenuRole:
                return self.children(of: kid, pid: pid, timeout: MenuLimits.openTimeout)
            case .success: continue
            case .failure(let f): return .failure(f)
            }
        }
        return .failure(.failed("no menu"))
    }

    /// The element at `path`, from the bar: the bar's child at the first index, then each next index
    /// among the items of the one before's menu. Each menu on the way (every part but the last) must
    /// have the title `ancestors` gives for it, and a menu, or the walk stops with `.moved`: the tree
    /// is not the one the Viewer was shown, whatever the item at the end is called.
    private func walk(pid: pid_t, to path: MenuPath, ancestors: [String]) -> Result<AXUIElement, MenuReadFailure> {
        guard ancestors.count == path.indexes.count - 1 else { return .failure(.moved) }
        let bar: AXUIElement
        switch menuBar(pid: pid) {
        case .success(let b): bar = b
        case .failure(let f): return .failure(f)
        }
        var level: [AXUIElement]
        switch children(of: bar, pid: pid, timeout: MenuLimits.attributeTimeout) {
        case .success(let c): level = c
        case .failure(let f): return .failure(f)
        }
        var element: AXUIElement? = nil
        for (depth, index) in path.indexes.enumerated() {
            if depth > 0, let menu = element {
                switch itemNow(menu, pid: pid) {
                case .success(let n):
                    guard ShownTitle.matches(now: n.title, shown: ancestors[depth - 1]) else { return .failure(.moved) }
                    switch menuItems(among: n.children, pid: pid) {
                    case .success(let k): level = k
                    case .failure(.failed): return .failure(.moved)
                    case .failure(let f): return .failure(f)
                    }
                case .failure(let f): return .failure(f)
                }
            }
            guard index < level.count else {
                return .failure(depth < path.indexes.count - 1 ? .moved : .failed("no item at \(path.id)"))
            }
            element = level[index]
        }
        guard let element else { return .failure(.failed("no item at \(path.id)")) }
        return .success(element)
    }

    private func children(of element: AXUIElement, pid: pid_t, timeout: Float) -> Result<[AXUIElement], MenuReadFailure> {
        switch value(of: element, kAXChildrenAttribute, pid: pid, timeout: timeout) {
        case .success(let v): return .success((v as? [AXUIElement]) ?? [])
        case .failure(let f): return .failure(f)
        }
    }

    /// One attribute, with `timeout` set on the element first; nil for a missing one (NoValue, unsupported).
    private func value(of element: AXUIElement, _ attribute: String, pid: pid_t, timeout: Float) -> Result<CFTypeRef?, MenuReadFailure> {
        AXUIElementSetMessagingTimeout(element, timeout)
        let started = MenuClock.now()
        var value: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        switch e {
        case .success: return .success(value)
        case .noValue, .attributeUnsupported: return .success(nil)
        default: return .failure(failure(e, started: started, pid: pid, timeout: timeout))
        }
    }

    /// Several attributes in one call, with the attribute timeout; a missing one (an AXValue holding an
    /// AX error, or CFNull) is nil.
    private func values(of element: AXUIElement, _ attributes: [String], pid: pid_t) -> Result<[CFTypeRef?], MenuReadFailure> {
        AXUIElementSetMessagingTimeout(element, MenuLimits.attributeTimeout)
        let started = MenuClock.now()
        var array: CFArray?
        let e = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &array)
        guard e == .success, let list = array as [AnyObject]? else {
            return .failure(failure(e, started: started, pid: pid, timeout: MenuLimits.attributeTimeout))
        }
        var out: [CFTypeRef?] = []
        for i in 0..<attributes.count {
            guard i < list.count else { out.append(nil); continue }
            let v = list[i] as CFTypeRef
            if CFGetTypeID(v) == AXValueGetTypeID() {
                let axValue = unsafeDowncast(v, to: AXValue.self)
                guard AXValueGetType(axValue) == .axError else { out.append(v); continue }
                var error = AXError.success
                _ = AXValueGetValue(axValue, .axError, &error)
                // A timed-out app answers the whole call with .cannotComplete; an error inside the
                // array is one attribute's: missing (NoValue), or an element gone meanwhile.
                if error == .invalidUIElement {
                    return .failure(failure(error, started: started, pid: pid, timeout: MenuLimits.attributeTimeout))
                }
                out.append(nil)
            } else if CFGetTypeID(v) == CFNullGetTypeID() {
                out.append(nil)
            } else {
                out.append(v)
            }
        }
        return .success(out)
    }

    /// An AX error as a failure. A timeout is `.cannotComplete` after at least 0.9 × `timeout`; a quick
    /// one, or an invalid element, from a process that has exited is `.gone`.
    private func failure(_ e: AXError, started: Double, pid: pid_t, timeout: Float) -> MenuReadFailure {
        switch e {
        case .apiDisabled: return .notTrusted
        case .cannotComplete where MenuClock.now() - started >= Double(timeout) * 0.9: return .notAnswering
        default: return Self.alive(pid) ? .failed(Self.axErrorName(e)) : .gone
        }
    }

    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// An AXError's name, for a log line.
    static func axErrorName(_ e: AXError) -> String {
        switch e {
        case .success: "success"
        case .failure: "failure"
        case .illegalArgument: "illegalArgument"
        case .invalidUIElement: "invalidUIElement"
        case .invalidUIElementObserver: "invalidUIElementObserver"
        case .cannotComplete: "cannotComplete"
        case .attributeUnsupported: "attributeUnsupported"
        case .actionUnsupported: "actionUnsupported"
        case .notificationUnsupported: "notificationUnsupported"
        case .notImplemented: "notImplemented"
        case .notificationAlreadyRegistered: "notificationAlreadyRegistered"
        case .notificationNotRegistered: "notificationNotRegistered"
        case .apiDisabled: "apiDisabled"
        case .noValue: "noValue"
        case .parameterizedAttributeUnsupported: "parameterizedAttributeUnsupported"
        case .notEnoughPrecision: "notEnoughPrecision"
        @unknown default: "AXError \(e.rawValue)"
        }
    }

    private func ms(since started: Double) -> Double { (MenuClock.now() - started) * 1000 }
}
#endif
