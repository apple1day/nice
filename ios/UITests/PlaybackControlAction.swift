import Foundation

// Playback, fullscreen and format buttons are not idempotent: repeating a
// successful tap can undo it or open a different screen. Retry only the safe
// preparation (showing controls / finding a usable hit point), never the tap.
@MainActor
enum PlaybackControlAction {
    enum Failure: Error, Equatable, LocalizedError {
        case notReady
        case completionTimedOut

        var errorDescription: String? {
            switch self {
            case .notReady:
                return "Playback control never became ready; no action was sent."
            case .completionTimedOut:
                return "Playback control was tapped once, but its result timed out; the action was not repeated."
            }
        }
    }

    static func perform(prepareAttempts: Int = 3,
                        isComplete: () -> Bool,
                        prepare: () -> Bool,
                        tap: () -> Void,
                        waitForCompletion: () -> Bool) throws {
        if isComplete() { return }

        var ready = false
        for _ in 0..<max(0, prepareAttempts) {
            if prepare() {
                ready = true
                break
            }
            // The requested state may arrive while the controls are appearing.
            if isComplete() { return }
        }
        guard ready else { throw Failure.notReady }

        // Keep this outside the preparation loop. From this point onward,
        // completion checks must only observe state and must not send input.
        // Do not resolve accessibility again between obtaining a ready hit
        // point and using it: the transport's visible interval is only 4s.
        tap()
        guard waitForCompletion() else { throw Failure.completionTimedOut }
    }
}
