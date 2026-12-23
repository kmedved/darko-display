// Derived from Sill (github.com/Saffsanity/sill) Sources/SillHost/PrivacyCurtain.swift (PointerHider and PointerCalls) at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import CoreFoundation
import CoreGraphics
import Darwin

/// The window server calls PointerHider makes. `live` looks the private ones up by name once, in the
/// frameworks the process already has loaded (dlopen, RTLD_NOLOAD first, then dlsym), never linked: a
/// macOS without them gives nil, the pointer stays visible and the curtain goes on.
public struct PointerCalls: Sendable {
    /// `CGSSetConnectionProperty(main, main, "SetsCursorInBackground", value)` on this process's own
    /// connection: lets an app in the background hide the pointer. Answers a CGError (0: success). Nil
    /// when this macOS has no such call.
    public var setsCursorInBackground: (@Sendable (Bool) -> Int32)?
    /// `CGDisplayHideCursor` (every display at once; it counts the hides). Answers a CGError.
    public var hideCursor: @Sendable () -> Int32
    /// `CGDisplayShowCursor`. Answers a CGError.
    public var showCursor: @Sendable () -> Int32

    public init(setsCursorInBackground: (@Sendable (Bool) -> Int32)?, hideCursor: @escaping @Sendable () -> Int32,
                showCursor: @escaping @Sendable () -> Int32) {
        self.setsCursorInBackground = setsCursorInBackground
        self.hideCursor = hideCursor
        self.showCursor = showCursor
    }

    /// `CGSConnectionID CGSMainConnectionID(void)`.
    private typealias MainConnectionID = @convention(c) () -> Int32
    /// `CGError CGSSetConnectionProperty(CGSConnectionID, CGSConnectionID, CFStringRef, CFTypeRef)`.
    private typealias SetConnectionProperty = @convention(c) (Int32, Int32, CFString, CFBoolean) -> Int32

    /// Where each private call is looked for, in order, and its names there. On macOS 27.2.1 CoreGraphics
    /// re-exports both from SkyLight.
    private static let places: [(image: String, main: String, set: String)] = [
        ("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", "CGSMainConnectionID", "CGSSetConnectionProperty"),
        ("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", "SLSMainConnectionID", "SLSSetConnectionProperty"),
    ]
    /// The property that lets an app in the background set the pointer, hidden included.
    private static let property = "SetsCursorInBackground"

    /// The window server's own calls.
    public static let live: PointerCalls = {
        var setter: (@Sendable (Bool) -> Int32)? = nil
        for place in places {
            guard let handle = dlopen(place.image, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(place.image, RTLD_LAZY),
                  let mainSymbol = dlsym(handle, place.main), let setSymbol = dlsym(handle, place.set) else { continue }
            let main = unsafeBitCast(mainSymbol, to: MainConnectionID.self)
            let set = unsafeBitCast(setSymbol, to: SetConnectionProperty.self)
            setter = { value in
                let connection = main()
                return set(connection, connection, PointerCalls.property as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
            }
            break
        }
        return PointerCalls(setsCursorInBackground: setter,
                            hideCursor: { CGDisplayHideCursor(CGMainDisplayID()).rawValue },
                            showCursor: { CGDisplayShowCursor(CGMainDisplayID()).rawValue })
    }()
}

/// This Mac's pointer while the curtain is up. macOS has one pointer: CoreGraphics' CGDisplayHideCursor
/// and CGDisplayShowCursor hide and show it on every screen at once and count the hides, but act only
/// for the app in front unless the app's own connection to the window server says it may set the pointer
/// from the background ("SetsCursorInBackground", set with the private CGSSetConnectionProperty). The
/// Host stays in the background while a Viewer uses the Mac (activating it would take the keys from the
/// app the Viewer uses), and its black windows ignore the mouse, so nothing public hides the pointer.
///
/// One hide at most is outstanding (`hidden`): hides and shows are balanced. The property is set just
/// before the hide and taken back just after its show. Shown again before every lift (WindowCurtain),
/// whatever the policy said, and by the window server when the Host's process ends (the hide is its
/// connection's). Missing calls or a refusal: the pointer stays visible, the curtain goes on, and the log
/// says so once. The Viewer's own pointer is unaffected: Glass Act draws it from where the Mac's is.
@MainActor
public final class PointerHider {
    private let calls: PointerCalls
    /// One log line (each failure once a run).
    public var log: (@MainActor (String) -> Void)?
    /// The Host's own hide is outstanding (one at most).
    public private(set) var hidden = false
    private var saidUnavailable = false
    private var saidRefused = false

    public init(calls: PointerCalls) {
        self.calls = calls
    }

    /// Hides the pointer now, once: the property first, then the hide; a hide that fails takes the
    /// property back.
    public func hide() {
        guard !hidden else { return }
        guard let set = calls.setsCursorInBackground else {
            if !saidUnavailable {
                saidUnavailable = true
                log?("Curtain: this Mac’s pointer stays visible on the black: this macOS has no CGSSetConnectionProperty.")
            }
            return
        }
        let property = set(true)
        guard property == 0 else { refused(property); return }
        let hid = calls.hideCursor()
        guard hid == 0 else {
            _ = set(false)
            refused(hid)
            return
        }
        hidden = true
    }

    /// While hidden: the property set again, then a show and a hide back to back, so the window server
    /// applies the hide afresh on every display (one hide still outstanding). Nothing if not hidden; only
    /// the refusal's line if macOS refuses the property, so a show never goes out that no hide follows.
    public func renew() {
        guard hidden, let set = calls.setsCursorInBackground else { return }
        let property = set(true)
        guard property == 0 else { refused(property); return }
        _ = calls.showCursor()
        _ = calls.hideCursor()
    }

    /// Shows it again now, if the Host hid it: the show (tried twice), then the property back. A show
    /// that fails leaves the property set, so nothing stops a later show; the hide ends with the Host's
    /// process anyway.
    public func show() {
        guard hidden else { return }
        var shown = calls.showCursor()
        if shown != 0 { shown = calls.showCursor() }
        hidden = false
        guard shown == 0 else {
            log?("Curtain: couldn’t show this Mac’s pointer again (error \(shown)); it comes back when Darko Host quits.")
            return
        }
        _ = calls.setsCursorInBackground?(false)
    }

    private func refused(_ code: Int32) {
        guard !saidRefused else { return }
        saidRefused = true
        log?("Curtain: this Mac’s pointer stays visible on the black: macOS didn’t let Darko Host hide it (error \(code)).")
    }
}
#endif
