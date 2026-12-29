#if STATION_UI_FIXTURES
import XCTest

extension ShellWindowStationStateScreenshotTests {
    @MainActor
    func testGlobalResumeIsHittableWithoutAnAudioRow() {
        let app = seeded("held")
        confirmFixtureDestination(in: app)
        let held = element("station.playback-held", in: app)
        XCTAssertTrue(held.waitForExistence(timeout: 8))
        let resume = app.buttons["station.playback-resume"]
        waitUntilHittable(resume)
        XCTAssertTrue(resume.isEnabled)
        XCTAssertGreaterThanOrEqual(resume.frame.width, 44)
        XCTAssertGreaterThanOrEqual(resume.frame.height, 44)
        XCTAssertFalse(element("station.chat", in: app).buttons["station.playback-resume"].exists)
        activate(resume)
        XCTAssertTrue(held.waitForNonExistence(timeout: 5))
        XCTAssertFalse(resume.exists)
    }

    @MainActor
    func testConnectedDockReplaysGlobalAudioAndTogglesMute() {
        let app = seeded("replayable")
        confirmFixtureDestination(in: app)
        let held = element("station.playback-held", in: app)
        XCTAssertTrue(held.waitForExistence(timeout: 8))
        let more = element("station.voice-dock.more", in: app)
        let roles = [XCUIElement.ElementType.button, .menuItem].map(\.rawValue)
        let actions = app.descendants(matching: .any).matching(NSPredicate(format: "elementType IN %@", roles))
        let mute = actions["station.voice-dock.mute"]
        for title in ["Mute", "Unmute"] {
            activate(more)
            XCTAssertTrue(mute.waitForExistence(timeout: 5))
            XCTAssertTrue(mute.label == title || mute.title == title, mute.debugDescription)
            selectDockMenuAction(mute, in: app)
            XCTAssertTrue(held.exists)
        }
        // Replay releases the controller's pause. Pressing it again must not pause the reply.
        for _ in 0..<2 {
            activate(more)
            XCTAssertTrue(mute.waitForExistence(timeout: 5))
            XCTAssertTrue(mute.label == "Mute" || mute.title == "Mute", mute.debugDescription)
            selectDockMenuAction(actions["station.voice-dock.replay"], in: app)
            XCTAssertTrue(held.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    func testCaptureSuppressionDisablesDockReplayAndKeepsMuteAvailable() {
        checkDisabledReplay(in: "captureSuppressed")
    }

    @MainActor
    func testTextOnlyConversationKeepsMuteAvailableWithoutReplayAudio() {
        checkDisabledReplay(in: "held")
    }
}

@MainActor
private extension ShellWindowStationStateScreenshotTests {
    func selectDockMenuAction(_ action: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        waitUntilHittable(action)
        XCTAssertTrue(action.isEnabled, action.debugDescription)
        #if os(macOS)
        action.click()
        #else
        let center = CGVector(dx: 0.5, dy: 0.5)
        action.coordinate(withNormalizedOffset: center).tap()
        #endif

        #if os(macOS)
        guard !action.waitForNonExistence(timeout: 2) else { return }
        app.typeKey(.escape, modifierFlags: [])
        #endif
        XCTAssertTrue(action.waitForNonExistence(timeout: 5))
    }

    func checkDisabledReplay(in state: String) {
        let app = seeded(state)
        confirmFixtureDestination(in: app)
        XCTAssertTrue(element("station.playback-held", in: app).waitForExistence(timeout: 8))
        activate(element("station.voice-dock.more", in: app))
        let replay = element("station.voice-dock.replay", in: app)
        XCTAssertTrue(replay.waitForExistence(timeout: 5))
        XCTAssertFalse(replay.isEnabled)
        activate(element("station.voice-dock.mute", in: app))
        activate(element("station.voice-dock.more", in: app))
        let unmute = element("station.voice-dock.mute", in: app)
        XCTAssertTrue(unmute.waitForExistence(timeout: 5))
        XCTAssertTrue(unmute.label == "Unmute" || unmute.title == "Unmute", unmute.debugDescription)
    }
}
#endif
