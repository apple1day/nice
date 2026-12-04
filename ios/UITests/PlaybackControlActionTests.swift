import XCTest

// These tests exercise the same action policy used by the real playback UI
// tests. A toggle models the destructive effect of accidentally tapping twice.
@MainActor
final class PlaybackControlActionTests: XCTestCase {
    func testAlreadyCompletedActionDoesNotTouchTheUI() throws {
        try PlaybackControlAction.perform(
            isComplete: { true },
            prepare: { XCTFail("An already completed action must not reveal controls"); return false },
            tap: { XCTFail("An already completed action must not be toggled again") },
            waitForCompletion: { XCTFail("The result is already available"); return false }
        )
    }

    func testControlCanBecomeReadyOnTheLastPreparationWithoutRepeatedTaps() throws {
        var preparations = 0
        var taps = 0
        var paused = false
        try PlaybackControlAction.perform(
            isComplete: { paused },
            prepare: { preparations += 1; return preparations == 3 },
            tap: { taps += 1; paused.toggle() },
            waitForCompletion: { paused }
        )
        XCTAssertEqual(preparations, 3)
        XCTAssertEqual(taps, 1)
        XCTAssertTrue(paused, "A retry must not resume a player that was just paused")
    }

    func testUnavailableControlFailsWithoutSendingAnAction() {
        var preparations = 0
        var taps = 0
        var waits = 0
        XCTAssertThrowsError(try PlaybackControlAction.perform(
            isComplete: { false },
            prepare: { preparations += 1; return false },
            tap: { taps += 1 },
            waitForCompletion: { waits += 1; return false }
        )) { error in
            XCTAssertEqual(error as? PlaybackControlAction.Failure, .notReady)
        }
        XCTAssertEqual(preparations, 3)
        XCTAssertEqual(taps, 0)
        XCTAssertEqual(waits, 0)
    }

    func testReadyHitPointIsUsedBeforeAnotherCompletionLookup() throws {
        var paused = false
        var taps = 0
        var prepared = false
        try PlaybackControlAction.perform(
            isComplete: {
                XCTAssertFalse(prepared && taps == 0,
                               "Another AX lookup can consume the ready control's visible interval")
                return paused
            },
            prepare: { prepared = true; return true },
            tap: { taps += 1; paused.toggle() },
            waitForCompletion: { paused }
        )
        XCTAssertEqual(taps, 1)
        XCTAssertTrue(paused)
    }

    func testCompletionWhileControlIsStillUnavailableDoesNotSendAnAction() throws {
        var completed = false
        var taps = 0
        var preparations = 0
        try PlaybackControlAction.perform(
            isComplete: { completed },
            prepare: { preparations += 1; completed = true; return false },
            tap: { taps += 1 },
            waitForCompletion: { XCTFail("The pending result already arrived"); return false }
        )
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(taps, 0)
    }

    func testLateObservedCompletionBeyondTheOldRetryWindowOnlyTapsOnce() throws {
        var paused = false
        var taps = 0
        var visibleAt = Date.distantFuture
        let observed: () -> Bool = { paused && Date() >= visibleAt }
        try PlaybackControlAction.perform(
            isComplete: observed,
            prepare: { true },
            tap: {
                taps += 1
                paused.toggle()
                // Both former helpers would retry before this result appeared
                // (at two or three seconds), undoing the first successful tap.
                visibleAt = Date().addingTimeInterval(3.25)
            },
            waitForCompletion: {
                let result = XCTNSPredicateExpectation(
                    predicate: NSPredicate { _, _ in observed() }, object: nil)
                return XCTWaiter.wait(for: [result], timeout: 8) == .completed
            }
        )
        XCTAssertEqual(taps, 1)
        XCTAssertTrue(paused)
        XCTAssertTrue(observed())
    }

    func testMissingCompletionFailsAfterOneTapWithoutUndoingTheAction() {
        var taps = 0
        var fullscreen = false
        var preparations = 0
        XCTAssertThrowsError(try PlaybackControlAction.perform(
            // The action succeeds, but its accessibility result never arrives.
            isComplete: { false },
            prepare: { preparations += 1; return true },
            tap: { taps += 1; fullscreen.toggle() },
            waitForCompletion: { false }
        )) { error in
            XCTAssertEqual(error as? PlaybackControlAction.Failure, .completionTimedOut)
        }
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(taps, 1)
        XCTAssertTrue(fullscreen, "A missing observation must not toggle fullscreen back off")
    }

    func testZeroPreparationBudgetDoesNotSendAnAction() {
        var taps = 0
        XCTAssertThrowsError(try PlaybackControlAction.perform(
            prepareAttempts: 0,
            isComplete: { false },
            prepare: { XCTFail("No preparation attempts were allowed"); return true },
            tap: { taps += 1 },
            waitForCompletion: { XCTFail("No action was sent"); return false }
        )) { error in
            XCTAssertEqual(error as? PlaybackControlAction.Failure, .notReady)
        }
        XCTAssertEqual(taps, 0)
    }
}
