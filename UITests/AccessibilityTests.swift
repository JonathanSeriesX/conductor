import XCTest

/// Run separately from the offline suite on a signed-in QA Mac. Only the account UUID is needed.
@MainActor final class AccessibilityTests: XCTestCase {
    private func launch(compose: Bool = false) throws -> XCUIApplication {
        continueAfterFailure = false
        let account = try XCTUnwrap(
            ProcessInfo.processInfo.environment["CONDUCTOR_QA_ACCOUNT"].flatMap(UUID.init(uuidString:)),
            "Set TEST_RUNNER_CONDUCTOR_QA_ACCOUNT to the Personal account UUID")
        let filters: [String: Any] = [
            "account": account.uuidString, "project": "QA", "scope": "Everything", "status": "Open",
            "assignee": "Any assignee", "reporter": "Any reporter", "updated": "Any time", "text": "",
            "sort": ["field": "Updated", "descending": true],
        ]
        let data = try JSONSerialization.data(withJSONObject: filters)
        let app = XCUIApplication()
        app.launchArguments = [
            "-ApplePersistenceIgnoreState", "YES", "-AppleLanguages", "(en)", "-lastList",
            "<" + data.map { String(format: "%02x", $0) }.joined() + ">",
        ]
        if compose { app.launchEnvironment["CONDUCTOR_SHOW"] = "create" }
        app.launch()
        XCTAssertTrue(app.windows["QA Scratch"].waitForExistence(timeout: 20))
        return app
    }

    func testList() throws {
        let app = try launch()
        XCTAssertTrue(
            app.windows["QA Scratch"].descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", "QA-", "QA-")
            ).firstMatch.waitForExistence(timeout: 15))
        try app.performAccessibilityAudit()
    }

    func testIssue() throws {
        let app = try launch()
        app.open(try XCTUnwrap(URL(string: "conductor://issue/QA-14")))
        XCTAssertTrue(app.windows["QA-14"].buttons["Copy QA-14"].waitForExistence(timeout: 15))
        try app.performAccessibilityAudit()
    }

    func testCompose() throws {
        let app = try launch(compose: true)
        XCTAssertTrue(app.windows["New Issue"].buttons["Create"].waitForExistence(timeout: 15))
        try app.performAccessibilityAudit()
    }
}
