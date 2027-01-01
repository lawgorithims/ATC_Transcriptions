import XCTest

/// NOT ONE OF THE APP'S TESTS. The CI job copies this file into its own checkout when UI tests are
/// to be run (ci/scripts/prepare.sh) and runs it before them (ci/scripts/run_ui_tests.sh). The
/// "AA" is there because XCTest runs the classes of a bundle in the order of their names.
///
/// The app asks for the device's location as it starts, and on a simulator that has just had the
/// app installed the system puts its question over the middle of the screen. Granting location
/// from outside beforehand does not last: xcodebuild installs the app again before the tests, and
/// the question was back for the first test that started the app. So the app is started here once,
/// the question is answered the way a pilot would answer it, and the listed tests find it settled.
final class AAFirstLaunchUITests: XCTestCase {

    func testTheLocationQuestionIsAnswered() {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES"]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 15) { allow.tap() }
        sleep(2)
        app.terminate()
    }
}
