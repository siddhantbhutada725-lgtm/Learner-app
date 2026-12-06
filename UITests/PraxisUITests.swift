import XCTest

final class PraxisUITests: XCTestCase {
    @MainActor
    func testNewSkillGenerationReachesReviewAndLaunchesWithinBaseline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["PRAXIS_UI_TESTING"] = "1"
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        let start = ContinuousClock.now
        app.launch()

        let newSkillButton = app.buttons["New skill…"]
        XCTAssertTrue(newSkillButton.waitForExistence(timeout: 5))
        XCTAssertLessThan(
            ContinuousClock.now - start,
            .seconds(5),
            "The app did not become interactive within the 5-second launch baseline"
        )

        newSkillButton.click()
        let description = app.descendants(matching: .any)["new-skill-description"]
        XCTAssertTrue(description.waitForExistence(timeout: 5))
        description.click()
        description.typeText("Data structures")

        let domain = app.descendants(matching: .any)["new-skill-domain"]
        XCTAssertTrue(domain.exists)
        domain.click()
        let domainChoice = domain.menuItems["Data Structures & Algorithms"]
        XCTAssertTrue(domainChoice.waitForExistence(timeout: 3))
        domainChoice.click()

        app.buttons["new-skill-generate"].click()
        XCTAssertTrue(app.staticTexts["Here's what I'd cover"]
            .waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["8 concepts"].exists)
    }
}
