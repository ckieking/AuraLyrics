import XCTest

final class AppSmokeTests: BaseUITestCase {

    func testCaptureMainTabs() throws {
        let app = launchApp(scenario: "app_smoke")
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        Thread.sleep(forTimeInterval: 1.0)
        capture("main_initial")

        let tabButtons = app.tabBars.buttons
        if tabButtons.count > 0 {
            for idx in 0..<tabButtons.count {
                let button = tabButtons.element(boundBy: idx)
                if button.exists && button.isHittable {
                    button.tap()
                    Thread.sleep(forTimeInterval: 0.8)
                    let label = button.label
                        .replacingOccurrences(of: " ", with: "_")
                        .replacingOccurrences(of: "/", with: "_")
                    capture("tab_\(idx)_\(label)")
                }
            }
        }
    }
}
