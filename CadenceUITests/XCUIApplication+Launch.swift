import XCTest

extension XCUIApplication {
    static func launchedForUITest() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment[UITestLaunch.key] = UITestLaunch.value
        app.launch()
        return app
    }
}
