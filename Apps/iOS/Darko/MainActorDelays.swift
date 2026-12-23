// darko-display (MIT). Work put off to a later main-actor turn: after a delay, or at the next change of observed state.
import Foundation
import Observation

/// Runs `body` after `seconds`, unless the task is cancelled first.
@MainActor @discardableResult
func after(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task {
        try? await Task.sleep(for: .seconds(seconds))
        if !Task.isCancelled { body() }
    }
}

/// Runs `body` once, on the turn after anything `read` read has changed.
@MainActor
func onNextChange(of read: () -> Void, _ body: @escaping @MainActor () -> Void) {
    withObservationTracking(read) {
        DispatchQueue.main.async { body() }
    }
}
