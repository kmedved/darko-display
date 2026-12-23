// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/MenuReader.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

import DarkoCore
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
    let object: AnyObject
    public init(_ object: AnyObject) { self.object = object }
}

/// One item (or one of the bar's menus) as read, with its index among its menu's children and its
/// element.
public struct MenuRead: Sendable {
    public let item: RawMenuItem
    public let index: UInt16
    public let element: MenuElement
    public init(item: RawMenuItem, index: UInt16, element: MenuElement) {
        self.item = item; self.index = index; self.element = element
    }
}

/// One menu's items as read.
public struct MenuItemsRead: Sendable {
    public let reads: [MenuRead]
    /// All the menu's children.
    public let total: Int
    /// The children not read: past `DarkoMenuWire.maxMenuItems`, or left when the read budget ran out. The
    /// Viewer is told how many more the Mac has.
    public let unread: Int
    public init(reads: [MenuRead], total: Int, unread: Int = 0) {
        self.reads = reads; self.total = total; self.unread = unread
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
    /// Any other error, in the log's words, or a path that names nothing.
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
        /// Found, but the mirror's last word right before AXPress (`commit`) refused it: nothing was
        /// pressed.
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
    /// The bar's menus but the Apple menu (index 0, never read), at most `DarkoMenuWire.maxTopMenus`.
    func topLevel(pid: Int32) async -> Result<[MenuRead], MenuReadFailure>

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
/// The live reader: Accessibility on `queue`. The bar's items are `kAXMenuBarAttribute`'s children, the
/// first the Apple menu, each with one AXMenu child whose children are the items; hidden items are left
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

    public func topLevel(pid: Int32) async -> Result<[MenuRead], MenuReadFailure> {
        await onQueue { [self] in Result { () throws(MenuReadFailure) in try readTop(pid: pid) } }
    }

    public func items(pid: Int32, opener: MenuElement?, path: MenuPath, shown: String, ancestors: [String]?,
                      until: Double) async -> Result<MenuItemsRead, MenuReadFailure> {
        await onQueue { [self] in
            Result { () throws(MenuReadFailure) in
                try readItems(pid: pid, of: Self.unwrap(opener), path: path, shown: shown, ancestors: ancestors, until: until)
            }
        }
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

    /// [AXTitle, AXEnabled] of each of the bar's menus but the Apple menu.
    private func readTop(pid: pid_t) throws(MenuReadFailure) -> [MenuRead] {
        dispatchPrecondition(condition: .onQueue(queue))
        guard AXIsProcessTrusted() else { throw .notTrusted }
        let bar = try children(of: menuBar(pid: pid), pid: pid, timeout: MenuLimits.attributeTimeout)
        var reads: [MenuRead] = []
        for (i, menu) in bar.enumerated().dropFirst().prefix(DarkoMenuWire.maxTopMenus) {
            let v = try values(of: menu, [kAXTitleAttribute, kAXEnabledAttribute], pid: pid)
            reads.append(MenuRead(item: RawMenuItem(title: v[0] as? String, enabled: v[1] as? Bool), index: UInt16(i),
                                  element: Self.wrap(menu)))
        }
        return reads
    }

    // MARK: One menu

    private static let itemAttributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute,
                                         "AXMenuItemMarkChar", "AXMenuItemCmdChar", "AXMenuItemCmdModifiers",
                                         "AXMenuItemCmdVirtualKey", "AXMenuItemCmdGlyph", kAXChildrenAttribute]

    /// The item's title and children come in one call, so a menu that is not the one shown is never
    /// opened (read) and validated. Then one `AXUIElementCopyMultipleAttributeValues` per item, no
    /// action names (every AXMenuItem has AXPress), and one more AXRole read of a titled item's first
    /// child. No more once `readBudget` has passed since the call began, or once
    /// an item as slow as the slowest so far would end past `until`; nothing at all past `until`.
    private func readItems(pid: pid_t, of parent: AXUIElement?, path: MenuPath, shown: String, ancestors: [String]?,
                           until: Double) throws(MenuReadFailure) -> MenuItemsRead {
        dispatchPrecondition(condition: .onQueue(queue))
        guard AXIsProcessTrusted() else { throw .notTrusted }
        let started = MenuClock.now()
        guard started < until else { throw .late }
        var opener: ItemNow?
        if let parent {
            do { opener = try itemNow(parent, pid: pid) }
            catch .failed {}                                     // no longer answering as it was (rebuilt): walk the path
        }
        if opener == nil {
            guard let ancestors else { throw .moved }            // nothing read on the way in this version
            opener = try itemNow(walk(pid: pid, to: path, ancestors: ancestors), pid: pid)
        }
        guard let opener, ShownTitle.matches(now: opener.title, shown: shown) else {
            throw .notShown(found: opener?.title ?? "")
        }
        let kids: [AXUIElement]
        do { kids = try menuItems(among: opener.children, pid: pid) }
        catch .failed { throw .moved }                           // the item shown there opens no menu now
        var reads: [MenuRead] = []
        var examined = 0
        // The slowest item so far: the read stops before one as slow would end past `until`.
        var slowest = 0.0
        for item in kids.prefix(DarkoMenuWire.maxMenuItems) {
            let itemStarted = MenuClock.now()
            if let raw = try read(item, pid: pid) {              // nil: not an AXMenuItem (its index still counts)
                reads.append(MenuRead(item: raw, index: UInt16(examined), element: Self.wrap(item)))
            }
            examined += 1
            let now = MenuClock.now()
            slowest = max(slowest, now - itemStarted)
            if now - started >= MenuLimits.readBudget || now + slowest >= until { break }
        }
        return MenuItemsRead(reads: reads, total: kids.count, unread: kids.count - examined)
    }

    /// One child of a menu, or nil when it is not an AXMenuItem (a menu lists only items; a custom view
    /// such as Finder's Tags has another role).
    private func read(_ item: AXUIElement, pid: pid_t) throws(MenuReadFailure) -> RawMenuItem? {
        let v = try values(of: item, Self.itemAttributes, pid: pid)
        guard (v[0] as? String) == kAXMenuItemRole else { return nil }
        let children = (v[9] as? [AXUIElement]) ?? []
        var raw = RawMenuItem(title: v[1] as? String, description: v[2] as? String, enabled: v[3] as? Bool,
                              mark: v[4] as? String, char: v[5] as? String, modifiers: (v[6] as? NSNumber)?.intValue,
                              virtualKey: (v[7] as? NSNumber)?.intValue, glyph: (v[8] as? NSNumber)?.intValue,
                              childCount: children.count)
        if let first = children.first, !MenuFormat.displayTitle(title: raw.title, description: raw.description).isEmpty {
            raw.firstChildRole = try value(of: first, kAXRoleAttribute, pid: pid, timeout: MenuLimits.attributeTimeout) as? String
        }
        return raw
    }

    // MARK: Pressing

    /// The item a press found, to be pressed, or its answer without a press.
    private enum Found: Sendable {
        case answer(MenuPressRead)
        case press(MenuElement, foundTitle: String?)
    }

    /// AppKit's item elements are positional: after an app replaced the items inside the same NSMenu,
    /// a kept element answers for whatever item is at its place now, and the title decides. A path of
    /// one part is one of the bar's menus: never pressed.
    private func findForPress(pid: pid_t, element: AXUIElement?, path: MenuPath, shownTitle: String, ancestors: [String]?) -> Found {
        dispatchPrecondition(condition: .onQueue(queue))
        func refused(_ why: MenuRefusal, foundTitle: String? = nil) -> Found {
            .answer(MenuPressRead(outcome: .refused(why), foundTitle: foundTitle))
        }
        guard AXIsProcessTrusted() else { return refused(.notTrusted) }
        guard path.indexes.count >= 2 else { return refused(.changed) }
        var found: (element: AXUIElement, item: ItemNow)?
        var foundTitle: String?
        do {
            if let element {
                do { found = (element, try itemNow(element, pid: pid)) }
                catch .failed {}                                 // no longer answering (rebuilt): found again below
            }
            if found == nil, let ancestors {
                do {
                    let again = try walk(pid: pid, to: path, ancestors: ancestors)
                    let item = try itemNow(again, pid: pid)
                    found = (again, item)
                    foundTitle = item.title
                } catch .failed {}                               // nothing at that path now
            }
        } catch .moved {
            return .answer(MenuPressRead(outcome: .moved))
        } catch {
            return refused(error.refusal)
        }
        guard let found else { return refused(.changed) }
        if let why = PressDecision.refusal(current: found.item.title, shown: shownTitle, enabled: found.item.enabled,
                                           hasChildren: !found.item.children.isEmpty) {
            return refused(why, foundTitle: foundTitle)
        }
        return .press(Self.wrap(found.element), foundTitle: foundTitle)
    }

    /// AXPress on the item found. An AppKit app answers it before it runs the action (measured: 2–3 ms); one
    /// that answers only after holds this queue until the timeout, which counts as pressed.
    private func pressNow(pid: pid_t, target element: MenuElement, foundTitle: String?) -> MenuPressRead {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let target = Self.unwrap(element) else { return MenuPressRead(outcome: .refused(.changed), foundTitle: foundTitle) }
        AXUIElementSetMessagingTimeout(target, MenuLimits.openTimeout)
        let started = MenuClock.now()
        let e = AXUIElementPerformAction(target, kAXPressAction as CFString)
        if e == .success { return MenuPressRead(outcome: .pressed, foundTitle: foundTitle) }
        if e == .cannotComplete, MenuClock.now() - started >= Double(MenuLimits.openTimeout) * 0.9 {
            return MenuPressRead(outcome: .pressedNoAnswer, foundTitle: foundTitle)
        }
        return MenuPressRead(outcome: .refused(failure(e, started: started, pid: pid, timeout: MenuLimits.openTimeout).refusal),
                             foundTitle: foundTitle)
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
    private func itemNow(_ element: AXUIElement, pid: pid_t) throws(MenuReadFailure) -> ItemNow {
        let v = try values(of: element, [kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXChildrenAttribute], pid: pid)
        return ItemNow(title: MenuFormat.displayTitle(title: v[0] as? String, description: v[1] as? String),
                       enabled: v[2] as? Bool, children: (v[3] as? [AXUIElement]) ?? [])
    }

    // MARK: Accessibility, typed

    private func menuBar(pid: pid_t) throws(MenuReadFailure) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        let bar = try value(of: app, kAXMenuBarAttribute, pid: pid, timeout: MenuLimits.attributeTimeout)
        guard let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { throw Self.alive(pid) ? .noMenuBar : .gone }
        return unsafeDowncast(bar, to: AXUIElement.self)
    }

    /// The menu among an item's children (the first AXMenu), and that menu's children: the first read
    /// of them makes the app validate the menu, so it gets `openTimeout`. `.failed` when the item has
    /// no menu.
    private func menuItems(among children: [AXUIElement], pid: pid_t) throws(MenuReadFailure) -> [AXUIElement] {
        for kid in children {
            let role = try value(of: kid, kAXRoleAttribute, pid: pid, timeout: MenuLimits.attributeTimeout) as? String
            if role == kAXMenuRole { return try self.children(of: kid, pid: pid, timeout: MenuLimits.openTimeout) }
        }
        throw .failed("no menu")
    }

    /// The element at `path`, from the bar: the bar's child at the first index, then each next index
    /// among the items of the one before's menu. Each menu on the way (every part but the last) must
    /// have the title `ancestors` gives for it, and a menu, or the walk stops with `.moved`: the tree
    /// is not the one the Viewer was shown, whatever the item at the end is called.
    private func walk(pid: pid_t, to path: MenuPath, ancestors: [String]) throws(MenuReadFailure) -> AXUIElement {
        guard ancestors.count == path.indexes.count - 1 else { throw .moved }
        var level = try children(of: menuBar(pid: pid), pid: pid, timeout: MenuLimits.attributeTimeout)
        for (index, title) in zip(path.indexes, ancestors) {
            guard index < level.count else { throw .moved }
            let menu = try itemNow(level[Int(index)], pid: pid)
            guard ShownTitle.matches(now: menu.title, shown: title) else { throw .moved }
            do { level = try menuItems(among: menu.children, pid: pid) }
            catch .failed { throw .moved }
        }
        guard let last = path.indexes.last, last < level.count else { throw .failed("no item at \(path.id)") }
        return level[Int(last)]
    }

    private func children(of element: AXUIElement, pid: pid_t, timeout: Float) throws(MenuReadFailure) -> [AXUIElement] {
        try value(of: element, kAXChildrenAttribute, pid: pid, timeout: timeout) as? [AXUIElement] ?? []
    }

    /// One attribute, with `timeout` set on the element first; nil for a missing one (NoValue, unsupported).
    private func value(of element: AXUIElement, _ attribute: String, pid: pid_t, timeout: Float) throws(MenuReadFailure) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, timeout)
        let started = MenuClock.now()
        var value: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        switch e {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        default: throw failure(e, started: started, pid: pid, timeout: timeout)
        }
    }

    /// Several attributes in one call, with the attribute timeout; a missing one (an AXValue holding an
    /// AX error, or CFNull) is nil.
    private func values(of element: AXUIElement, _ attributes: [String], pid: pid_t) throws(MenuReadFailure) -> [CFTypeRef?] {
        AXUIElementSetMessagingTimeout(element, MenuLimits.attributeTimeout)
        let started = MenuClock.now()
        var array: CFArray?
        let e = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &array)
        guard e == .success, let list = array as [AnyObject]? else {
            throw failure(e, started: started, pid: pid, timeout: MenuLimits.attributeTimeout)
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
                    throw failure(error, started: started, pid: pid, timeout: MenuLimits.attributeTimeout)
                }
                out.append(nil)
            } else {
                out.append(CFGetTypeID(v) == CFNullGetTypeID() ? nil : v)
            }
        }
        return out
    }

    /// An AX error as a failure. A timeout is `.cannotComplete` after at least 0.9 × `timeout`; a quick
    /// one, or an invalid element, from a process that has exited is `.gone`.
    private func failure(_ e: AXError, started: Double, pid: pid_t, timeout: Float) -> MenuReadFailure {
        switch e {
        case .apiDisabled: .notTrusted
        case .cannotComplete where MenuClock.now() - started >= Double(timeout) * 0.9: .notAnswering
        default: Self.alive(pid) ? .failed("AXError \(e.rawValue)") : .gone
        }
    }

    private static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}
#endif
