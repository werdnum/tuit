import XCTest

nonisolated final class OfflineUITests: XCTestCase {
    struct Config: Decodable { var base: String; var token: String; var taskID: String }

    private func fixtureConfig() async throws -> Config {
        let url = URL(string: "http://localhost:18089/config")!
        let required = ProcessInfo.processInfo.environment["TUIT_OFFLINE_FIXTURE_REQUIRED"] == "1"
        let (data, response): (Data, URLResponse)
        if required {
            (data, response) = try await URLSession.shared.data(from: url)
        } else {
            guard let result = try? await URLSession.shared.data(from: url) else {
                throw XCTSkip("Run npm run test:ios:offline for the real-backend offline UI test")
            }
            (data, response) = result
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Config.self, from: data)
    }

    @MainActor func testOfflineColdLaunchCaptureAndReconnect() async throws {
        continueAfterFailure = false
        let config = try await fixtureConfig()
        func mode(_ value: String) async throws {
            _ = try await URLSession.shared.data(from: URL(string: config.base + "/mode/" + value)!)
        }
        try await mode("online")
        let app = XCUIApplication()
        app.launchEnvironment = ["TUIT_SERVER": config.base, "TUIT_TOKEN": config.token, "TUIT_RESET_OFFLINE": "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Offline fixture task"].firstMatch.waitForExistence(timeout: 20))
        // Open detail once and wait for its server-backed brief/history to load.
        app.staticTexts["Offline fixture task"].firstMatch.tap()
        let briefText = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "A saved brief for a flight")).firstMatch
        XCTAssertTrue(briefText.waitForExistence(timeout: 10))
        app.buttons["task-copy-text-button"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Copied task as plain text"].firstMatch.waitForExistence(timeout: 5))
        app.terminate()
        try await mode("offline")
        app.launchEnvironment["TUIT_RESET_OFFLINE"] = nil
        app.launch()
        XCTAssertTrue(app.staticTexts["Offline fixture task"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Offline · showing saved data"].waitForExistence(timeout: 10))
        app.staticTexts["Offline fixture task"].firstMatch.tap()
        XCTAssertTrue(briefText.waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        let capture = app.descendants(matching: .any).matching(identifier: "capture-field").firstMatch
        guard capture.waitForExistence(timeout: 10) else {
            XCTFail("Capture field missing after navigating back")
            return
        }
        capture.tap()
        let title = "Captured during flight \(UUID().uuidString.prefix(8))"
        capture.typeText(title + "\n")
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Durable offline capture after cold launch"
        attachment.lifetime = .keepAlways
        add(attachment)
        try await mode("online")
        // Smaller CI simulators may place this row under the floating tab bar.
        // Wait for any foreground replay to finish and bring the control fully into view.
        app.swipeUp()
        let sync = app.buttons["Sync now"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true AND hittable == true"), object: sync)
        guard await XCTWaiter.fulfillment(of: [ready], timeout: 30) == .completed else {
            XCTFail("Sync control did not become ready")
            return
        }
        sync.tap()
        XCTAssertTrue(app.staticTexts["Everything is synced."].waitForExistence(timeout: 30))
        app.tabBars.buttons["Tasks"].tap()
        let capturedRow = app.staticTexts[title].firstMatch
        if !capturedRow.waitForExistence(timeout: 15) {
            app.swipeUp()
            XCTAssertTrue(capturedRow.waitForExistence(timeout: 10))
        }
        app.terminate()
    }

    @MainActor func testBrowseTasksAndAreaBridges() async throws {
        continueAfterFailure = false
        let config = try await fixtureConfig()
        func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: config.base + path)!)
            req.httpMethod = method
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (respData, _) = try await URLSession.shared.data(for: req)
            return (try? JSONSerialization.jsonObject(with: respData) as? [String: Any]) ?? [:]
        }
        _ = try await URLSession.shared.data(from: URL(string: config.base + "/mode/online")!)

        let area = "a\(UUID().uuidString.prefix(5).lowercased())"
        let mineTitle = "My \(area) check"
        let agentTitle = "Agent \(area) scan"
        let doneTitle = "Done \(area) patch"
        let mineCreated = try await request("POST", "/api/tasks", body: ["title": mineTitle, "area": area])
        let mineId = (mineCreated["task"] as? [String: Any])?["id"] as? String ?? ""
        let agentCreated = try await request("POST", "/api/tasks", body: ["title": agentTitle, "area": area, "next_actor": "agent:claude"])
        let agentId = (agentCreated["task"] as? [String: Any])?["id"] as? String ?? ""
        let doneCreated = try await request("POST", "/api/tasks", body: ["title": doneTitle, "area": area])
        let doneId = (doneCreated["task"] as? [String: Any])?["id"] as? String ?? ""
        _ = try await request("POST", "/api/tasks/\(doneId)/complete", body: [:])
        _ = try await request("PATCH", "/api/areas/\(area)", body: ["hidden_by_default": true])

        let app = XCUIApplication()
        app.launchEnvironment = ["TUIT_SERVER": config.base, "TUIT_TOKEN": config.token, "TUIT_RESET_OFFLINE": "1"]
        app.launch()

        // Hidden area lives in the More dropdown on Now -> pick it to show my task and bridge to Tasks.
        let moreMenu = app.buttons["area-chip-more"].firstMatch
        XCTAssertTrue(moreMenu.waitForExistence(timeout: 20))
        moreMenu.tap()
        let areaChip = app.buttons["#\(area)"].firstMatch
        XCTAssertTrue(areaChip.waitForExistence(timeout: 10))
        areaChip.tap()
        XCTAssertTrue(app.staticTexts[mineTitle].firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts[agentTitle].exists)

        let browseArea = app.buttons["browse-area-button"].firstMatch
        XCTAssertTrue(browseArea.waitForExistence(timeout: 10))
        browseArea.tap()

        // Lands on Tasks filtered to #area, showing both mine and the agent's task.
        XCTAssertTrue(app.staticTexts[agentTitle].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts[mineTitle].firstMatch.exists)
        XCTAssertFalse(app.staticTexts[doneTitle].exists)

        // Switching to Closed in #area shows the completed task.
        let closedChip = app.buttons["state-chip-closed"].firstMatch
        XCTAssertTrue(closedChip.waitForExistence(timeout: 10))
        closedChip.tap()
        XCTAssertTrue(app.staticTexts[doneTitle].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts[agentTitle].exists)

        // Tapping the area badge on a task detail page jumps straight to active Tasks in that area.
        app.staticTexts[doneTitle].firstMatch.tap()
        let badge = app.buttons["task-area-badge"].firstMatch
        XCTAssertTrue(badge.waitForExistence(timeout: 10))
        badge.tap()
        XCTAssertTrue(app.staticTexts[agentTitle].firstMatch.waitForExistence(timeout: 15))
        app.terminate()

        // Clean up active tasks so subsequent UI tests start with a compact list.
        if !mineId.isEmpty { _ = try? await request("POST", "/api/tasks/\(mineId)/complete", body: [:]) }
        if !agentId.isEmpty { _ = try? await request("POST", "/api/tasks/\(agentId)/complete", body: [:]) }
    }

    @MainActor func testTaskPartsDisplayNavigationAndCreation() async throws {
        continueAfterFailure = false
        let config = try await fixtureConfig()
        func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: config.base + path)!)
            req.httpMethod = method
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (respData, _) = try await URLSession.shared.data(for: req)
            return (try? JSONSerialization.jsonObject(with: respData) as? [String: Any]) ?? [:]
        }
        _ = try await URLSession.shared.data(from: URL(string: config.base + "/mode/online")!)

        let tag = UUID().uuidString.prefix(6)
        let parentTitle = "Europe trip \(tag)"
        let firstPartTitle = "Plan dates \(tag)"
        let addedPartTitle = "Book Eurostar \(tag)"

        let parentCreated = try await request("POST", "/api/tasks", body: ["title": parentTitle])
        let parentId = (parentCreated["task"] as? [String: Any])?["id"] as? String ?? ""
        XCTAssertFalse(parentId.isEmpty)
        let firstPartCreated = try await request("POST", "/api/tasks", body: ["title": firstPartTitle, "parent_id": parentId])
        let firstPartId = (firstPartCreated["task"] as? [String: Any])?["id"] as? String ?? ""
        XCTAssertFalse(firstPartId.isEmpty)

        let app = XCUIApplication()
        app.launchEnvironment = [
            "TUIT_SERVER": config.base,
            "TUIT_TOKEN": config.token,
            "TUIT_RESET_OFFLINE": "1",
            "TUIT_OPEN": parentId,
        ]
        app.launch()

        // Parent task shows its existing part in the Parts section.
        XCTAssertTrue(app.staticTexts[parentTitle].firstMatch.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts[firstPartTitle].firstMatch.waitForExistence(timeout: 15))

        // Add another part from the parent task detail screen.
        let addPartButton = app.buttons["task-add-part-button"].firstMatch
        XCTAssertTrue(addPartButton.waitForExistence(timeout: 10))
        addPartButton.tap()
        let titleField = app.descendants(matching: .any).matching(identifier: "add-part-title").firstMatch
        XCTAssertTrue(titleField.waitForExistence(timeout: 10))
        titleField.tap()
        titleField.typeText(addedPartTitle)
        app.navigationBars["Add a part"].buttons["Add"].tap()
        XCTAssertTrue(app.staticTexts[addedPartTitle].firstMatch.waitForExistence(timeout: 15))

        // Tapping a part opens it and shows a tappable "Part of <parent>" link back to the parent.
        app.staticTexts[firstPartTitle].firstMatch.tap()
        let partOfLink = app.buttons["task-part-of-link"].firstMatch
        XCTAssertTrue(partOfLink.waitForExistence(timeout: 15))
        partOfLink.tap()
        XCTAssertTrue(app.staticTexts[addedPartTitle].firstMatch.waitForExistence(timeout: 15))

        app.terminate()
        _ = try? await request("POST", "/api/tasks/\(parentId)/complete", body: ["open_parts": "done"])
    }

    @MainActor func testHandOffAndAskQuestionRecipientPickers() async throws {
        continueAfterFailure = false
        let config = try await fixtureConfig()
        func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: config.base + path)!)
            req.httpMethod = method
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (respData, _) = try await URLSession.shared.data(for: req)
            return (try? JSONSerialization.jsonObject(with: respData) as? [String: Any]) ?? [:]
        }
        _ = try await URLSession.shared.data(from: URL(string: config.base + "/mode/online")!)

        let title = "Picker check \(UUID().uuidString.prefix(6))"
        let created = try await request("POST", "/api/tasks", body: ["title": title, "visibility": "private"])
        let taskId = (created["task"] as? [String: Any])?["id"] as? String ?? ""
        XCTAssertFalse(taskId.isEmpty)

        let app = XCUIApplication()
        app.launchEnvironment = [
            "TUIT_SERVER": config.base,
            "TUIT_TOKEN": config.token,
            "TUIT_RESET_OFFLINE": "1",
            "TUIT_OPEN": taskId,
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 20))

        // Hand off sheet: To picker, private warning, custom agent name, and Cancel without sending.
        let handOffRow = app.staticTexts["Hand off…"].firstMatch
        XCTAssertTrue(handOffRow.waitForExistence(timeout: 10))
        handOffRow.tap()

        let privateWarning = app.staticTexts["Private tasks can only go to you or your agents. Make it household first."].firstMatch
        XCTAssertTrue(privateWarning.waitForExistence(timeout: 10))

        let toPicker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'To,'")).firstMatch
        XCTAssertTrue(toPicker.waitForExistence(timeout: 10))
        toPicker.tap()
        XCTAssertTrue(app.buttons["Alex (me)"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sam"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Anyone"].firstMatch.exists)
        let handOffAgentOption = app.buttons["An agent…"].firstMatch
        XCTAssertTrue(handOffAgentOption.exists)
        handOffAgentOption.tap()

        XCTAssertFalse(privateWarning.exists)
        let agentField = app.textFields["Agent name, e.g. family-assistant"].firstMatch
        XCTAssertTrue(agentField.waitForExistence(timeout: 5))
        let handOffSubmit = app.navigationBars["Hand off"].buttons["Hand off"].firstMatch
        XCTAssertFalse(handOffSubmit.isEnabled)

        agentField.tap()
        agentField.typeText("custom-bot")
        XCTAssertTrue(handOffSubmit.isEnabled)

        toPicker.tap()
        app.buttons["Sam"].firstMatch.tap()
        XCTAssertTrue(privateWarning.waitForExistence(timeout: 5))

        toPicker.tap()
        app.buttons["An agent…"].firstMatch.tap()
        XCTAssertEqual(agentField.value as? String, "custom-bot")

        app.navigationBars["Hand off"].buttons["Cancel"].firstMatch.tap()

        // Ask a question sheet: Ask picker, no private warning, custom agent name, and Cancel without sending.
        let askRow = app.staticTexts["Ask a question…"].firstMatch
        XCTAssertTrue(askRow.waitForExistence(timeout: 10))
        askRow.tap()

        XCTAssertTrue(app.navigationBars["Ask a question"].waitForExistence(timeout: 10))
        XCTAssertFalse(privateWarning.exists)

        let askPicker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ask,'")).firstMatch
        XCTAssertTrue(askPicker.waitForExistence(timeout: 10))
        askPicker.tap()
        XCTAssertTrue(app.buttons["Alex (me)"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sam"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Anyone"].firstMatch.exists)
        let askAgentOption = app.buttons["An agent…"].firstMatch
        XCTAssertTrue(askAgentOption.exists)
        askAgentOption.tap()

        XCTAssertTrue(agentField.waitForExistence(timeout: 5))
        agentField.tap()
        agentField.typeText("question-bot")

        askPicker.tap()
        app.buttons["Sam"].firstMatch.tap()
        askPicker.tap()
        app.buttons["An agent…"].firstMatch.tap()
        XCTAssertEqual(agentField.value as? String, "question-bot")

        app.navigationBars["Ask a question"].buttons["Cancel"].firstMatch.tap()
        app.terminate()

        // Confirm neither sheet sent a real handoff or question.
        let after = try await request("GET", "/api/tasks/\(taskId)")
        let afterTask = after["task"] as? [String: Any]
        let nextActor = afterTask?["next_actor"] as? [String: Any]
        XCTAssertEqual(nextActor?["kind"] as? String, "user")
        XCTAssertEqual(nextActor?["user"] as? String, "alex")
        XCTAssertTrue(afterTask?["question"] is NSNull || afterTask?["question"] == nil)

        _ = try? await request("POST", "/api/tasks/\(taskId)/complete", body: [:])
    }
}
