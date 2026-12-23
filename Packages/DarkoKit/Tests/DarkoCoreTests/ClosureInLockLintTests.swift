import Foundation
import Testing

/// No lock keeps a closure as its state: every `withLock` re-abstracts the stored closure through its `inout`
/// writeback, wrapping it in one more thunk, so each read goes one call deeper. The Viewer's lease clock, an
/// `OSAllocatedUnfairLock<@Sendable () -> UInt64>`, overflowed its queue's 512 KB stack that way after ~100 s of
/// leases. Box the closure in a struct (`LeaseClock { var read }`) instead.
@Suite struct ClosureInLockLintTests {

    /// The repository's root (this file is `Packages/DarkoKit/Tests/DarkoCoreTests/…`).
    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let scanned = ["Apps", "Packages", "Server", "Tests", "vendor/glassact/Sources", "vendor/glassact/Apps",
                          "vendor/glassact/Tests"]

    /// A lock whose generic argument is (or holds) a function type, or one made with a closure literal as its state.
    static let closureInLock = #"\b(?:OSAllocatedUnfairLock|Mutex|Atomic)\s*"#
        + #"(?:<(?:[^>]|->)*->|(?:<.*>)?\s*\(\s*(?:initialState:|uncheckedState:)?\s*\{)"#

    /// Every violation in `text`, comment lines skipped.
    static func violations(in text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { number, rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("//"), line.range(of: closureInLock, options: .regularExpression) != nil else {
                return nil
            }
            return "\(number + 1): \(line)"
        }
    }

    @Test func theLintCatchesEveryForm() {
        #expect(!Self.violations(in: "let c = OSAllocatedUnfairLock<@Sendable () -> UInt64>(initialState: { 0 })").isEmpty)
        #expect(!Self.violations(in: "let p = Mutex<((Bool) -> Void)?>(nil)").isEmpty)
        #expect(!Self.violations(in: "let c = OSAllocatedUnfairLock(initialState: { MonotonicClock.nowUS })").isEmpty)
        #expect(!Self.violations(in: "let m = Mutex({ 1 })").isEmpty)
        #expect(Self.violations(in: "let m = Mutex<[String: Int]>([:])").isEmpty)
        #expect(Self.violations(in: "let m = OSAllocatedUnfairLock(initialState: LeaseClock(read: { 0 }))").isEmpty,
                "a closure inside a struct is the fix")
        #expect(Self.violations(in: "let m = Mutex<(count: Int, frame: Frame?)>((0, nil))").isEmpty)
        #expect(Self.violations(in: "let m = MyMutex<() -> Void>({})").isEmpty, "another type")
        #expect(Self.violations(in: "// OSAllocatedUnfairLock<() -> Int>").isEmpty, "a comment")
    }

    @Test func noLockKeepsAClosureAsItsState() {
        let fm = FileManager.default
        let skipped: Set<String> = [".build", ".git", ".claude", "DerivedData", "ThirdParty", "node_modules"]
        var files = 0
        var violations: [String] = []
        for dir in Self.scanned {
            let url = Self.repoRoot.appendingPathComponent(dir)
            guard let walk = fm.enumerator(at: url, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walk {
                if skipped.contains(file.lastPathComponent) || file.lastPathComponent.hasPrefix(".build") {
                    walk.skipDescendants()
                    continue
                }
                guard file.pathExtension == "swift", file.lastPathComponent != "ClosureInLockLintTests.swift",
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                files += 1
                let path = file.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
                violations += Self.violations(in: text).map { "\(path):\($0)" }
            }
        }
        #expect(files > 100, "setup: the sources were found (\(files) files under \(Self.repoRoot.path))")
        #expect(violations.isEmpty, """
            A lock keeps a closure as its state: box it in a struct (see this suite's comment, the \
            edb0254 lease-clock stack overflow):
            \(violations.joined(separator: "\n"))
            """)
    }
}
