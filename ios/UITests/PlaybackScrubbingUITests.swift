import XCTest

// Use real screen coordinates, not accessibility adjustment or calls into the
// scrub controller. This exercises UIKit hit testing and the production layers.
@MainActor final class PlaybackScrubbingUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["--ui-test-playback"]
        app.launch()
        XCTAssertTrue(element("uiTestPlaybackPhase").waitForExistence(timeout: 10),
                      "Player fixture failed to launch: \(app.debugDescription)")
        waitUntil("The fake decoder should be playing") {
            self.element("uiTestPlaybackPhase").label == "playing"
        }
        XCTAssertEqual(element("uiTestCurrentItem").label, "uitest-1.mp4")
        XCTAssertEqual(try integer("uiTestSeekCount"), 0)
    }

    override func tearDown() async throws {
        app?.terminate()
        XCUIDevice.shared.orientation = .portrait
        app = nil
    }

    func testTrackDragsSeekForwardAndBackwardWithoutBouncing() throws {
        // Playback starts near 10%; both gestures deliberately start on the
        // track away from the thumb, which was difficult to acquire previously.
        let forward = try dragProgress(from: 0.35, to: 0.78, phase: "playing")
        let backward = try dragProgress(from: 0.62, to: 0.23, phase: "playing")
        XCTAssertGreaterThan(forward - backward, 45)
    }

    func testPausedPlaybackRemainsPausedAfterDragging() throws {
        try tapTransport("togglePlaybackButton", expecting: "Pause should reach the playback model") {
            self.element("uiTestPlaybackPhase").label == "paused"
        }
        let target = try dragProgress(from: 0.30, to: 0.62, phase: "paused")
        XCTAssertEqual(try number("uiTestPlaybackSeconds"), target, accuracy: 0.01)
        XCTAssertEqual(element("uiTestPlaybackPhase").label, "paused")
    }

    func testSBSFormatSwitchKeepsPausedPositionAndExitsFullscreen() throws {
        try tapTransport("togglePlaybackButton", expecting: "Pause before changing the video format") {
            self.element("uiTestPlaybackPhase").label == "paused"
        }
        let pausedAt = try number("uiTestPlaybackSeconds")
        let formats = element("videoFormatButton")
        let fullscreen = element("toggleFullscreenButton")
        XCTAssertEqual(formats.value as? String, "普通播放")
        formats.tap()
        waitUntil("VR enters the fixed stereo panorama without restarting playback") {
            formats.value as? String == "360° · 左右 SBS · 双眼" && fullscreen.value as? String == "全屏"
        }
        XCTAssertEqual(element("uiTestPlaybackPhase").label, "paused")
        XCTAssertEqual(try number("uiTestPlaybackSeconds"), pausedAt, accuracy: 0.01)
        formats.tap()
        app.buttons["exitPanoramaVR"].tap()
        waitUntil("Leaving VR restores ordinary playback") {
            formats.value as? String == "普通播放" && fullscreen.value as? String == "普通"
        }
        XCTAssertEqual(element("uiTestPlaybackPhase").label, "paused")
        XCTAssertEqual(try number("uiTestPlaybackSeconds"), pausedAt, accuracy: 0.01)
        XCTAssertEqual(try integer("uiTestAttachCount"), 1)
        XCTAssertEqual(try integer("uiTestLoadCount"), 1)
        XCTAssertEqual(try integer("uiTestStopCount"), 0)
    }

    func testFullscreenLandscapeAndNextVideoKeepDraggingAvailable() throws {
        let fullscreen = app.buttons["toggleFullscreenButton"]
        try tapTransport("toggleFullscreenButton", expecting: "The production player should enter fullscreen") {
            fullscreen.exists && fullscreen.value as? String == "全屏"
        }
        _ = try dragProgress(from: 0.32, to: 0.68, phase: "playing")

        XCUIDevice.shared.orientation = .landscapeLeft
        waitUntil("The player should finish rotating to landscape") {
            self.app.windows.firstMatch.frame.width > self.app.windows.firstMatch.frame.height
        }
        _ = try dragProgress(from: 0.60, to: 0.24, phase: "playing")

        try ensureControlsVisible()
        XCTAssertTrue(element("nextVideoButton").isEnabled)
        element("nextVideoButton").tap()
        waitUntil("Next should attach a new player to the production hierarchy") {
            self.element("uiTestCurrentItem").label == "uitest-2.mp4"
                && self.element("uiTestPlaybackPhase").label == "playing"
        }
        _ = try dragProgress(from: 0.30, to: 0.73, phase: "playing")
    }

    func testDelayedPauseAndResumeFeedbackDoesNotRepeatTouches() throws {
        // Hide the result for longer than both old retry windows (2s / 3s).
        // The production view still receives real touches with its normal HUD
        // deadline; only the test's observation of completion is delayed.
        for phase in ["paused", "playing"] {
            let taps = try tapTransport("togglePlaybackButton", expecting: "Reach \(phase) with one touch",
                                        observationDelay: 3.5) {
                self.element("uiTestPlaybackPhase").label == phase
            }
            XCTAssertEqual(taps, 1, "Delayed feedback must not toggle playback a second time")
            let tick = try integer("uiTestTickCount")
            waitUntil("Decoder updates should continue after the control action") {
                (Int(self.element("uiTestTickCount").label) ?? -1) >= tick + 3
            }
            XCTAssertEqual(element("uiTestPlaybackPhase").label, phase)
        }
    }

    func testDelayedFullscreenAndVRFeedbackDoesNotRepeatTouches() throws {
        // A paused player keeps its HUD visible under the production policy.
        // This lets delayed AX observations verify format/fullscreen values
        // without relying on hidden controls remaining in the AX tree.
        try tapTransport("togglePlaybackButton", expecting: "Pause before delayed format feedback") {
            self.element("uiTestPlaybackPhase").label == "paused"
        }
        let pausedAt = try number("uiTestPlaybackSeconds")
        let fullscreen = app.buttons["toggleFullscreenButton"]
        for state in ["全屏", "普通"] {
            let taps = try tapTransport("toggleFullscreenButton", expecting: "Reach \(state) with one touch",
                                        observationDelay: 3.5) {
                fullscreen.exists && fullscreen.value as? String == state
            }
            XCTAssertEqual(taps, 1, "Delayed feedback must not reverse the fullscreen action")
            XCTAssertEqual(fullscreen.value as? String, state)
        }

        let formats = app.buttons["videoFormatButton"]
        let settings = app.navigationBars["VR 设置"]
        let taps = try tapTransport("videoFormatButton", expecting: "Enter VR without opening its settings",
                                    observationDelay: 3.5) {
            formats.exists && formats.value as? String == "360° · 左右 SBS · 双眼"
        }
        XCTAssertEqual(taps, 1, "A second format tap would open VR settings")
        XCTAssertFalse(settings.exists, "Entering VR must not also present the settings sheet")
        XCTAssertEqual(element("uiTestPlaybackPhase").label, "paused")
        XCTAssertEqual(try number("uiTestPlaybackSeconds"), pausedAt, accuracy: 0.01)
        XCTAssertEqual(try integer("uiTestAttachCount"), 1)
        XCTAssertEqual(try integer("uiTestLoadCount"), 1)
        XCTAssertEqual(try integer("uiTestStopCount"), 0)
    }

    @discardableResult
    private func dragProgress(from startFraction: CGFloat, to endFraction: CGFloat,
                              phase: String, file: StaticString = #filePath,
                              line: UInt = #line) throws -> Double {
        // Read probes before revealing the controls. Each AX lookup is a round
        // trip, and the production player correctly auto-hides after four seconds.
        let seeksBefore = try integer("uiTestSeekCount")
        let frame = try ensureControlsVisible(file: file, line: line)
        XCTAssertGreaterThan(frame.width, 120, "Progress must fill the controls", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.height, 44, "Touch height must stay usable", file: file, line: line)
        // Reuse the frame just observed, without resolving the slider again
        // between showing the controls and putting the finger down.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: frame.minX + frame.width * startFraction, dy: frame.midY))
        let end = origin.withOffset(CGVector(dx: frame.minX + frame.width * endFraction, dy: frame.midY))
        start.press(forDuration: 0.35, thenDragTo: end)

        waitUntil("Releasing a drag must perform exactly one engine seek", file: file, line: line) {
            Int(self.element("uiTestSeekCount").label) == seeksBefore + 1
        }
        let target = try number("uiTestLastSeek")
        // Allow the visual track's thumb inset without copying its geometry.
        XCTAssertEqual(target, Double(endFraction) * 120, accuracy: 8, file: file, line: line)
        XCTAssertEqual(element("uiTestPlaybackPhase").label, phase, file: file, line: line)

        let tickAtRelease = try integer("uiTestTickCount")
        waitUntil("Several decoder updates must arrive after release", file: file, line: line) {
            (Int(self.element("uiTestTickCount").label) ?? -1) >= tickAtRelease + 3
        }
        XCTAssertEqual(try integer("uiTestSeekCount"), seeksBefore + 1,
                       "A single gesture must not commit more than once", file: file, line: line)
        let seconds = try number("uiTestPlaybackSeconds")
        XCTAssertGreaterThanOrEqual(seconds, target - 0.1, "Playback must not snap back", file: file, line: line)
        XCTAssertLessThan(seconds, target + 6, "Playback should continue near the selected time", file: file, line: line)

        // Check the user's actual elapsed-time label as well as the engine probe.
        try ensureControlsVisible(file: file, line: line)
        let displayed = try displayedSeconds(element("playbackElapsedTime").label)
        XCTAssertEqual(displayed, try number("uiTestPlaybackSeconds"), accuracy: 2, file: file, line: line)
        return target
    }

    @discardableResult
    private func ensureControlsVisible(file: StaticString = #filePath, line: UInt = #line) throws -> CGRect {
        let progress = element("playbackProgressSlider")
        // The bottom-left point is inside the transport's 16pt horizontal
        // padding in portrait, landscape and fullscreen. When visible, its
        // background reveals controls and renews the deadline; when hidden,
        // the underlying video surface shows them. It never toggles them off
        // or activates a button, unlike tapping the middle of the video.
        let surface = element("playbackSurfaceToggle")
        XCTAssertTrue(surface.exists, file: file, line: line)
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.95)).tap()
        waitUntil("Progress must be visible and ready to receive real touches", file: file, line: line) {
            progress.isHittable
        }
        // One snapshot supplies both properties. Do not perform three separate
        // AX lookups on every visibility poll or conflate layout/enable failures.
        let snapshot = try progress.snapshot()
        XCTAssertTrue(snapshot.isEnabled, "Visible progress is disabled: \(snapshot.dictionaryRepresentation)",
                      file: file, line: line)
        return snapshot.frame
    }

    @discardableResult
    private func tapTransport(_ identifier: String, expecting message: String,
                              observationDelay: TimeInterval = 0,
                              _ completed: @escaping () -> Bool) throws -> Int {
        try PlaybackControlTap.perform(in: app, button: app.buttons[identifier],
                                       surface: element("playbackSurfaceToggle"), expecting: message,
                                       observationDelay: observationDelay, until: completed)
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func integer(_ identifier: String) throws -> Int {
        try XCTUnwrap(Int(element(identifier).label), "Missing numeric probe: \(identifier)")
    }

    private func number(_ identifier: String) throws -> Double {
        try XCTUnwrap(Double(element(identifier).label), "Missing numeric probe: \(identifier)")
    }

    private func displayedSeconds(_ label: String) throws -> Double {
        let parts = label.split(separator: ":").compactMap { Double($0) }
        XCTAssertTrue(parts.count == 2 || parts.count == 3, "Unexpected elapsed time: \(label)")
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private func waitUntil(_ message: String, timeout: TimeInterval = 6,
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @escaping () -> Bool) {
        // Predicate expectations defer their first poll. Use readiness already
        // available now before spending the player's four-second visible window.
        if condition() { return }
        let predicate = NSPredicate { _, _ in condition() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        guard result != .completed else { return }

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Playback UI wait failure"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let details = playbackFailureDiagnostics()
        let hierarchy = app.debugDescription
        let attachment = XCTAttachment(string: details + "\n\n" + hierarchy)
        attachment.name = "Playback accessibility state"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTFail(message + "\n" + details + "\n\n" + hierarchy, file: file, line: line)
    }

    private func playbackFailureDiagnostics() -> String {
        func describe(_ candidate: XCUIElement) -> String {
            guard candidate.exists else { return "exists=false" }
            guard let snapshot = try? candidate.snapshot() else { return "exists=true, snapshot unavailable" }
            return "exists=true, hittable=\(candidate.isHittable), enabled=\(snapshot.isEnabled), "
                + "frame=\(snapshot.frame), width>120=\(snapshot.frame.width > 120), "
                + "height>=44=\(snapshot.frame.height >= 44), "
                + "identifier=\(snapshot.identifier), label=\(snapshot.label)"
        }
        // A label candidate is diagnostic only; gestures must still find the
        // actual identifier so an inherited parent ID cannot silently pass.
        let byLabel = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "播放进度")).firstMatch
        return "Progress by identifier: \(describe(element("playbackProgressSlider")))\n"
            + "Progress by label: \(describe(byLabel))"
    }
}
