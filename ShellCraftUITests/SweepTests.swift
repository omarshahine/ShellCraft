import XCTest

final class SweepTests: XCTestCase {
    @MainActor func testDiscardButtonAndEscapeRequireConfirmation() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        let original = "alias sample='echo sample'\n"
        try original.write(to: fixture, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        app.staticTexts["Aliases"].click()
        app.buttons["Add Alias"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let name = sheet.textFields["Alias Name"]
        name.click()
        name.typeText("another")
        let command = sheet.textFields["Command or expansion"]
        command.click()
        command.typeText("echo another")
        sheet.buttons["Save"].click()
        let unsaved = app.staticTexts["Unsaved Changes"]
        XCTAssertTrue(unsaved.waitForExistence(timeout: 3))

        app.buttons["Discard"].click()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.buttons["Cancel"].click()
        XCTAssertTrue(unsaved.exists)

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(unsaved.exists)
        alert.buttons["Discard Changes"].click()
        XCTAssertFalse(unsaved.exists)
        XCTAssertEqual(try String(contentsOf: fixture, encoding: .utf8), original)
    }

    @MainActor func testEnvironmentPreviewRetainsLiteralExpression() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        try "export SAMPLE='$HOME'\n".write(to: fixture, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: fixture)
            try? FileManager.default.removeItem(atPath: fixture.path + ".backups")
        }
        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        app.staticTexts["Environment"].click()
        let row = app.staticTexts["SAMPLE"]
        row.click()
        row.rightClick()
        app.menuItems["Edit Variable"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let key = sheet.textFields["VARIABLE_NAME"]
        key.click()
        key.typeKey("a", modifierFlags: .command)
        key.typeText("RENAMED")
        XCTAssertTrue(sheet.staticTexts["export RENAMED='$HOME'"].waitForExistence(timeout: 3))
        let value = sheet.textFields["Value"]
        value.click()
        value.typeKey("a", modifierFlags: .command)
        value.typeText("prefix $HOME")
        XCTAssertTrue(sheet.staticTexts["export RENAMED=\"prefix $HOME\""].waitForExistence(timeout: 3))
    }

    @MainActor func testUnsafeKeychainServiceEditKeepsEditorOpen() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        let original = "export SAMPLE=$(security find-generic-password -a 'demo-account' -w)\n"
        try original.write(to: fixture, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: fixture)
            try? FileManager.default.removeItem(atPath: fixture.path + ".backups")
        }
        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        app.staticTexts["Environment"].click()
        let row = app.staticTexts["SAMPLE"]
        row.click()
        row.rightClick()
        app.menuItems["Edit Variable"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let service = sheet.textFields["env/MY_SECRET"]
        service.click()
        service.typeKey("a", modifierFlags: .command)
        service.typeText("demo/new")
        sheet.buttons["Save"].click()
        XCTAssertTrue(sheet.exists)
        XCTAssertTrue(sheet.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "cannot be safely edited")).firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(try String(contentsOf: fixture, encoding: .utf8), original)
    }

    @MainActor func testUnmarkedAliasReopensAsAutomatic() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        try "alias sample='echo sample'\n".write(to: fixture, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: fixture)
            try? FileManager.default.removeItem(atPath: fixture.path + ".backups")
        }
        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        let alias = app.staticTexts["sample"]
        alias.click()
        alias.rightClick()
        app.menuItems["Edit Alias"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertEqual(sheet.popUpButtons["Category"].value as? String, "Automatic")
        let expansion = sheet.textFields["Command or expansion"]
        expansion.click()
        expansion.typeKey("a", modifierFlags: .command)
        expansion.typeText("git status")
        sheet.buttons["Save"].click()
        app.buttons["Save"].click()
        let saved = NSPredicate { _, _ in
            guard let text = try? String(contentsOf: fixture, encoding: .utf8) else { return false }
            return text.contains("git status") && !text.contains("shellcraft-category")
        }
        expectation(for: saved, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
    }

    @MainActor func testExplicitGeneralCategorySurvivesSave() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: fixture)
            try? FileManager.default.removeItem(atPath: fixture.path + ".backups")
        }
        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10))
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        app.buttons["Add Alias"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        sheet.textFields["Alias Name"].click()
        sheet.textFields["Alias Name"].typeText("sample")
        sheet.textFields["Command or expansion"].click()
        sheet.textFields["Command or expansion"].typeText("git status")
        sheet.popUpButtons["Category"].click()
        app.menuItems["General"].click()
        sheet.buttons["Save"].click()
        app.buttons["Save"].click()
        let saved = NSPredicate { _, _ in
            (try? String(contentsOf: fixture, encoding: .utf8).contains("# shellcraft-category: General")) == true
        }
        expectation(for: saved, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
    }

    private enum FixtureConfigurationError: Error { case requiresDebugConfiguration }

    private func requireFixtureConfiguration() throws {
        #if !DEBUG
        throw FixtureConfigurationError.requiresDebugConfiguration
        #endif
    }

    @MainActor func testDisabledAliasIsSavedAndFailureRetainsUnsavedState() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: fixture)
            try? FileManager.default.removeItem(atPath: fixture.path + ".backups")
        }
        // The UI-test scheme builds a separate app identifier and Debug fixture mode.
        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10), "Refusing to edit without fixture mode")
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        XCTAssertTrue(app.buttons["Add Alias"].waitForExistence(timeout: 10))
        app.buttons["Add Alias"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        sheet.textFields["Alias Name"].click()
        sheet.textFields["Alias Name"].typeText("sample")
        sheet.textFields["Command or expansion"].click()
        sheet.textFields["Command or expansion"].typeText("echo sample")
        sheet.checkBoxes["Enabled"].click()
        sheet.buttons["Save"].click()
        XCTAssertTrue(app.staticTexts["Unsaved Changes"].waitForExistence(timeout: 3))
        app.buttons["Save"].click()
        let saved = NSPredicate { _, _ in
            (try? String(contentsOf: fixture, encoding: .utf8).contains("# alias sample=")) == true
        }
        expectation(for: saved, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(app.staticTexts["Unsaved Changes"].exists)

        app.buttons["Add Alias"].click()
        sheet.textFields["Alias Name"].click()
        sheet.textFields["Alias Name"].typeText("another")
        sheet.textFields["Command or expansion"].click()
        sheet.textFields["Command or expansion"].typeText("echo another")
        sheet.buttons["Save"].click()
        // Replace the synthetic destination with a directory to force a write failure.
        try FileManager.default.removeItem(at: fixture)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        app.buttons["Save"].click()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 3))
        app.alerts.buttons["OK"].click()
        XCTAssertTrue(app.staticTexts["Unsaved Changes"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["Unsaved changes in Aliases"].exists)
    }

    @MainActor func testEnvironmentEditorAcceptsEmptyAndPreservesWhitespace() throws {
        try requireFixtureConfiguration()
        continueAfterFailure = false
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-ui-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: fixture)
            try? FileManager.default.removeItem(atPath: fixture.path + ".backups")
        }
        let app = XCUIApplication()
        app.launchEnvironment["SHELLCRAFT_TEST_CONFIG"] = fixture.path
        app.launch()
        defer { app.terminate() }
        let fixtureMode = app.staticTexts["fixture-mode"]
        XCTAssertTrue(fixtureMode.waitForExistence(timeout: 10), "Refusing to edit without fixture mode")
        XCTAssertEqual(fixtureMode.value as? String, fixture.path)
        app.staticTexts["Environment"].click()
        app.buttons["Add Variable"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        sheet.textFields["VARIABLE_NAME"].click()
        sheet.textFields["VARIABLE_NAME"].typeText("SAMPLE_EMPTY")
        XCTAssertTrue(sheet.buttons["Save"].isEnabled)
        sheet.buttons["Save"].click()
        app.buttons["Add Variable"].click()
        sheet.textFields["VARIABLE_NAME"].click()
        sheet.textFields["VARIABLE_NAME"].typeText("SAMPLE_SPACES")
        sheet.textFields["Value"].click()
        sheet.textFields["Value"].typeText(" sample ")
        sheet.buttons["Save"].click()
        app.buttons["Save"].click()
        let saved = NSPredicate { _, _ in
            guard let text = try? String(contentsOf: fixture, encoding: .utf8) else { return false }
            return text.contains("SAMPLE_EMPTY=\"\"") && text.contains("SAMPLE_SPACES=\" sample \"")
        }
        expectation(for: saved, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
    }
}
