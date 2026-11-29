import XCTest

extension XCUIApplication {
    nonisolated static func launchedForUITest() -> XCUIApplication {
        MainActor.assumeIsolated {
            let app = XCUIApplication()
            app.launchEnvironment[UITestLaunch.key] = UITestLaunch.value
            app.launch()
            return app
        }
    }
}
