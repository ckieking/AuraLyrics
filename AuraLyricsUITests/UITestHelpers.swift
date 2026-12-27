import XCTest

/// Shared base class for UI and Live Activity visual verification tests.
class BaseUITestCase: XCTestCase {
    private var captureCounter = 0

    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUpWithError() throws {
        continueAfterFailure = true
        captureCounter = 0
    }

    /// Launches the app with a named harness scenario and optional env overrides.
    @discardableResult
    func launchApp(
        scenario: String,
        extraEnv: [String: String] = [:]
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments.append("-UITestMode")
        app.launchEnvironment["UI_TEST_SCENARIO"] = scenario

        let runnerEnv = ProcessInfo.processInfo.environment
        let passthroughKeys = [
            "UI_TEST_LYRIC",
            "UI_TEST_SECONDARY",
            "UI_TEST_TRACK",
            "UI_TEST_ARTIST",
            "UI_TEST_COMPACT_STYLE",
            "UI_TEST_IS_LIGHT",
            "UI_TEST_STEP_INTERVAL"
        ]
        for key in passthroughKeys {
            if let value = runnerEnv[key], !value.isEmpty {
                app.launchEnvironment[key] = value
            }
        }

        for (key, value) in extraEnv {
            app.launchEnvironment[key] = value
        }

        app.launch()
        return app
    }

    /// Captures the full device screen (including SpringBoard and Dynamic Island).
    func capture(_ name: String) {
        captureCounter += 1
        let prefix = String(format: "%02d", captureCounter)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(prefix)_\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Waits until the debug harness reports that the Live Activity is active or stale.
    func waitForLiveActivityReady(in app: XCUIApplication, timeout: TimeInterval = 12) throws {
        let status = app.staticTexts["ui_test_status"]
        XCTAssertTrue(status.waitForExistence(timeout: timeout), "Harness status label did not appear")

        let predicate = NSPredicate(format: "label != 'IDLE' AND label != 'STARTING'")
        let exp = XCTNSPredicateExpectation(predicate: predicate, object: status)
        let result = XCTWaiter.wait(for: [exp], timeout: timeout)
        XCTAssertEqual(result, .completed, "Live Activity did not leave STARTING state; current=\(status.label)")

        if status.label == "ERROR" {
            let errorElement = app.staticTexts["ui_test_error"]
            let errorText = errorElement.exists ? errorElement.label : "Unknown error"
            XCTFail("Live Activity failed to start: \(errorText)")
        }
    }

    /// Navigates to Home Screen so the Dynamic Island compact pill is rendered.
    func goHomeAndWait(_ seconds: TimeInterval = 1.5) {
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: seconds)
    }

    /// Long-presses the top-center Dynamic Island region to open the expanded view.
    func longPressDynamicIsland(holdSeconds: TimeInterval = 1.0, settleSeconds: TimeInterval = 0.8) {
        let anchor = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.032))
        anchor.press(forDuration: holdSeconds)
        Thread.sleep(forTimeInterval: settleSeconds)
    }

    /// Taps outside the Dynamic Island to collapse the expanded presentation.
    func collapseDynamicIsland(settleSeconds: TimeInterval = 0.6) {
        let outside = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        outside.tap()
        Thread.sleep(forTimeInterval: settleSeconds)
    }

    /// Pulls down Notification Center / Lock Screen shade to reveal the Live Activity banner.
    func openNotificationCenter(settleSeconds: TimeInterval = 1.0) {
        let start = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.005))
        let end = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.78))
        start.press(forDuration: 0.05, thenDragTo: end)
        Thread.sleep(forTimeInterval: settleSeconds)
    }

    /// Dismisses Notification Center by swiping up from the bottom edge.
    func closeNotificationCenter(settleSeconds: TimeInterval = 0.6) {
        let start = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.96))
        let end = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        start.press(forDuration: 0.05, thenDragTo: end)
        Thread.sleep(forTimeInterval: settleSeconds)
    }
}
