import XCTest

final class DynamicIslandTests: BaseUITestCase {

    func testCompactAndExpandedShort() throws {
        let app = launchApp(scenario: "dynamic_island_short")
        try waitForLiveActivityReady(in: app)
        capture("short_app_ready")

        goHomeAndWait(1.8)
        capture("short_compact")

        longPressDynamicIsland()
        capture("short_expanded")

        collapseDynamicIsland()
        openNotificationCenter()
        capture("short_lock_screen")
        closeNotificationCenter()
    }

    func testCompactAndExpandedLong() throws {
        let app = launchApp(scenario: "dynamic_island_long")
        try waitForLiveActivityReady(in: app)

        goHomeAndWait(1.8)
        capture("long_compact")

        longPressDynamicIsland()
        capture("long_expanded")

        collapseDynamicIsland()
        openNotificationCenter()
        capture("long_lock_screen")
        closeNotificationCenter()
    }

    func testCompactStyles() throws {
        let app = launchApp(scenario: "dynamic_island_styles")
        try waitForLiveActivityReady(in: app)

        let styleNames = ["artworkAndText", "iconAndText", "textOnly"]
        for (index, styleName) in styleNames.enumerated() {
            if index > 0 {
                app.activate()
                let advanceButton = app.buttons["ui_test_advance_btn"]
                XCTAssertTrue(advanceButton.waitForExistence(timeout: 5))
                advanceButton.tap()
                let status = app.staticTexts["ui_test_status"]
                let predicate = NSPredicate(format: "label == %@", "UPDATED:\(index)")
                let exp = XCTNSPredicateExpectation(predicate: predicate, object: status)
                XCTAssertEqual(XCTWaiter.wait(for: [exp], timeout: 5), .completed)
                Thread.sleep(forTimeInterval: 0.4)
            }

            goHomeAndWait(1.5)
            capture("style_\(styleName)_compact")
        }
    }

    func testDynamicLineCycling() throws {
        let app = launchApp(
            scenario: "dynamic_island_cycling",
            extraEnv: ["UI_TEST_STEP_INTERVAL": "2.0"]
        )
        try waitForLiveActivityReady(in: app)

        goHomeAndWait(1.0)
        capture("cycle_step_1_compact")

        Thread.sleep(forTimeInterval: 2.2)
        capture("cycle_step_2_compact")

        Thread.sleep(forTimeInterval: 2.2)
        capture("cycle_step_3_compact")

        Thread.sleep(forTimeInterval: 2.2)
        capture("cycle_step_4_compact")

        longPressDynamicIsland()
        capture("cycle_final_expanded")
    }

    func testStalePresentation() throws {
        let app = launchApp(scenario: "dynamic_island_stale")
        try waitForLiveActivityReady(in: app)

        goHomeAndWait(1.8)
        capture("stale_compact")

        longPressDynamicIsland()
        capture("stale_expanded")

        collapseDynamicIsland()
        openNotificationCenter()
        capture("stale_lock_screen")
        closeNotificationCenter()
    }

    func testCustomScenario() throws {
        let scenario = ProcessInfo.processInfo.environment["UI_TEST_CUSTOM_SCENARIO"] ?? "dynamic_island_short"
        let app = launchApp(scenario: scenario)
        try waitForLiveActivityReady(in: app)

        goHomeAndWait(1.8)
        capture("custom_compact")

        longPressDynamicIsland()
        capture("custom_expanded")

        collapseDynamicIsland()
        openNotificationCenter()
        capture("custom_lock_screen")
        closeNotificationCenter()
    }
}
