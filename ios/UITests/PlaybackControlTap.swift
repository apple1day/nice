import XCTest

/// Uses the production hit targets without retrying a non-idempotent action.
@MainActor
enum PlaybackControlTap {
    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    @discardableResult
    static func perform(in app: XCUIApplication, button: XCUIElement, surface: XCUIElement,
                        expecting message: String, timeout: TimeInterval = 10,
                        observationDelay: TimeInterval = 0,
                        until completed: @escaping () -> Bool) throws -> Int {
        var target: XCUICoordinate?
        var tapCount = 0
        var observeAfter: TimeInterval?
        let observedCompletion = {
            if let observeAfter, ProcessInfo.processInfo.systemUptime < observeAfter { return false }
            return completed()
        }

        do {
            try PlaybackControlAction.perform(isComplete: observedCompletion, prepare: {
                let bounds = app.frame
                guard surface.exists else { return false }
                // This point reveals the HUD or renews its visible interval;
                // it is padding, not a transport button or the video toggle.
                let revealPoint = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.95))
                revealPoint.tap()
                guard button.waitForExistence(timeout: 2), button.isHittable,
                      let snapshot = try? button.snapshot(), snapshot.isEnabled else { return false }
                let frame = snapshot.frame
                guard !frame.isEmpty, frame.midX.isFinite, frame.midY.isFinite,
                      bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return false }
                target = app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: frame.midX - bounds.minX, dy: frame.midY - bounds.minY))
                // AX readiness queries may consume the default four-second
                // interval. Renew it using only the safe padding, then use the
                // cached target immediately without another AX query.
                revealPoint.tap()
                return true
            }, tap: {
                // prepare() has validated and cached this point. Do not spend
                // the four-second HUD interval resolving another AX hit point.
                tapCount += 1
                target!.tap()
                // The delay is used only by regression tests to simulate late
                // observation after a real touch, beyond the old retry window.
                observeAfter = ProcessInfo.processInfo.systemUptime + observationDelay
            }, waitForCompletion: {
                if observedCompletion() { return true }
                let changed = XCTNSPredicateExpectation(
                    predicate: NSPredicate { _, _ in observedCompletion() }, object: nil)
                return XCTWaiter.wait(for: [changed], timeout: timeout) == .completed
            })
            return tapCount
        } catch {
            let details = "\(message)\nControl: \(button.identifier); target taps: \(tapCount); error: \(error)"
                + "\n\(button.debugDescription)\n\n\(app.debugDescription)"
            XCTContext.runActivity(named: "Playback control failure") { activity in
                let screenshot = XCTAttachment(screenshot: app.screenshot())
                screenshot.name = "Playback control screen"
                screenshot.lifetime = .keepAlways
                activity.add(screenshot)
                let hierarchy = XCTAttachment(string: details)
                hierarchy.name = "Playback control accessibility state"
                hierarchy.lifetime = .keepAlways
                activity.add(hierarchy)
            }
            throw Failure(errorDescription: details)
        }
    }
}
