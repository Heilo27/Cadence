import Foundation

/// Process-level facts about where the app is running.
enum AppEnvironment {
    /// True when the app is hosting an XCTest / Swift Testing run.
    ///
    /// Under `xcodebuild test` the app launches as the test host. Its normal startup would
    /// seed the DEBUG sample books and start the background prosody pass over them, with
    /// FoundationModels failing in a loop on the simulator; the tests finish in seconds but
    /// the host never goes idle, so `xcodebuild` hangs. Startup work that is only useful to a
    /// human using the app checks this and stays off. `XCTestConfigurationFilePath` is set by
    /// the test runner in the host's environment.
    static var isRunningTests: Bool { isRunningTests(environment: ProcessInfo.processInfo.environment) }

    /// Pure form of the check, so it can be tested without a real environment.
    static func isRunningTests(environment: [String: String]) -> Bool {
        isUnitTestHost(environment: environment) || isUITestLaunch(environment: environment)
    }

    static func isUnitTestHost(environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
    }

    static func isUITestLaunch(environment: [String: String]) -> Bool {
        environment[UITestLaunch.key] == UITestLaunch.value
    }
}
