// Ported from Duo Desktop patches/glassact-auto-unlock.patch (Tests/CoreTests/UnlockTypingGateTests.swift) at
// 8249be0. MIT, Copyright (c) 2026 Ben Thompson. darko-display changes: Swift Testing; the off-console case.
import DuoDerived
import Testing

@Suite("Unlock typing gate")
struct UnlockTypingGateTests {
    typealias Step = UnlockTypingGate.Step

    func run(_ screen: (Double) -> UnlockLockScreen, until: Double = 15)
        -> (types: [(Double, Bool)], wakes: [Double], end: Step?) {
        var gate = UnlockTypingGate(now: 0)
        var types: [(Double, Bool)] = [], wakes: [Double] = [], end: Step?
        var t = 0.0
        while t <= until {
            switch gate.step(now: t, screen(t)) {
            case let .type(seen): types.append((t, seen))
            case .wakeDisplay: wakes.append(t)
            case .notLocked: end = .notLocked
            case .notReady: end = .notReady
            case .wait, .finished: break
            }
            t = ((t + UnlockTypingGate.interval) * 10).rounded() / 10
        }
        return (types, wakes, end)
    }

    @Test func timing() {
        #expect(UnlockTypingGate.interval == 0.1 && UnlockTypingGate.settle == 0.4)
        #expect(UnlockTypingGate.fallbackSettle == 2.5 && UnlockTypingGate.deadline == 10)
        #expect(UnlockTypingGate.wakeEvery == 2)
    }

    /// A lock during a session (the field appears 0.8 s after the lock): nothing is typed before the field is there
    /// and settled, then it is typed exactly once.
    @Test func typesOnceOnlyAfterFieldReadyAndSettled() throws {
        let r = run { t in UnlockLockScreen(locked: true, displayAwake: true, fieldReady: t >= 0.8) }
        #expect(r.types.count == 1)
        let first = try #require(r.types.first)
        #expect(abs(first.0 - (0.8 + UnlockTypingGate.settle)) <= 0.11)
        #expect(first.1, "typed on the field signal")
        #expect(r.wakes.isEmpty)
    }

    /// The field flickering (shown, gone, back) restarts the settle time.
    @Test func fieldMustHoldForSettle() throws {
        let r = run { t in
            UnlockLockScreen(locked: true, displayAwake: true, fieldReady: t >= 0.2 && !(0.4 ... 0.5).contains(t))
        }
        #expect(r.types.count == 1)
        #expect(try #require(r.types.first).0 >= 0.6 + UnlockTypingGate.settle - 0.01)
    }

    /// A display that is asleep is woken first, and typed into only once it is awake and ready.
    @Test func asleepDisplayIsWokenFirst() throws {
        let r = run { t in UnlockLockScreen(locked: true, displayAwake: t >= 1.0, fieldReady: t >= 1.3) }
        #expect(r.wakes.first == 0)
        #expect(r.types.count == 1)
        #expect(try #require(r.types.first).0 >= 1.3 + UnlockTypingGate.settle - 0.01)
    }

    /// With no field signal at all, an awake, locked display is never typed into (Fable review §2: the password
    /// typed blind could land in whatever has the keyboard): the gate gives up at its deadline, `.notReady`.
    @Test func noFieldSignalNeverTypes() throws {
        let r = run { _ in UnlockLockScreen(locked: true, displayAwake: true, fieldReady: false) }
        #expect(r.types.isEmpty)
        #expect(r.end == .notReady)
        var gate = UnlockTypingGate(now: 0)
        var t = 0.0
        var answer: Step = .wait
        while t < UnlockTypingGate.deadline + 1, answer == .wait {
            answer = gate.step(now: t, UnlockLockScreen(locked: true, displayAwake: true, fieldReady: false))
            t += UnlockTypingGate.interval
        }
        #expect(answer == .notReady && t >= UnlockTypingGate.deadline)
        // A field that shows late, but in time, is still typed into once it has settled.
        let late = run { t in UnlockLockScreen(locked: true, displayAwake: true, fieldReady: t >= 9.0) }
        #expect(late.types.count == 1 && late.types.first?.1 == true)
    }

    /// A display that never wakes is never typed into; the gate gives up at its deadline, waking it every 2 s.
    @Test func neverAwakeGivesUp() {
        var gate = UnlockTypingGate(now: 0)
        var steps: [Step] = []
        var t = 0.0
        while t <= 12 {
            steps.append(gate.step(now: t, UnlockLockScreen(locked: true, displayAwake: false, fieldReady: false)))
            t += 0.1
        }
        #expect(!steps.contains { if case .type = $0 { true } else { false } })
        #expect(steps.contains(.notReady))
        #expect(steps.filter { $0 == .wakeDisplay }.count > 1, "woken again while it stays asleep")
        #expect(steps.last == .finished)
    }

    /// Unlocked meanwhile (by hand): nothing typed.
    @Test func unlockedMeanwhileTypesNothing() {
        var gate = UnlockTypingGate(now: 0)
        #expect(gate.step(now: 0, UnlockLockScreen(locked: true, displayAwake: true, fieldReady: false)) == .wait)
        #expect(gate.step(now: 0.1, UnlockLockScreen(locked: false, displayAwake: true, fieldReady: true)) == .notLocked)
        #expect(gate.step(now: 0.6, UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true)) == .finished)
    }

    /// Another user has the screen (fast user switching): never typed into, whatever the lock screen shows.
    @Test func offConsoleTypesNothing() {
        let r = run { t in
            UnlockLockScreen(locked: true, onConsole: t < 0.3, displayAwake: true, fieldReady: true) // before settle
        }
        #expect(r.types.isEmpty && r.end == .notLocked)
        var gate = UnlockTypingGate(now: 0)
        let away = UnlockLockScreen(locked: true, onConsole: false, displayAwake: false, fieldReady: false)
        #expect(gate.step(now: 0, away) == .notLocked) // not even woken
        #expect(gate.finished)
        #expect(UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true).onConsole) // the default
    }
}
