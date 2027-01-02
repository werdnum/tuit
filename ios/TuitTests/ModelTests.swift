import Foundation
import Testing
@testable import Tuit

// Responses captured from a real server (npm run local), so a wire change shows up here.
private let nowJSON = #"""
{"date":"2026-09-30","area":null,"areas":["home","tuit"],"plan":[{"item":{"task":{"id":"rwznkqt5","seq":2,"title":"water plants","brief":"","next_action":"","done_means":"","owner":"alex","visibility":"household","next_actor":{"kind":"user","user":"alex"},"actor_since":"2026-09-29T23:01:39.194Z","state":"open","close_reason":"","closed_at":null,"waiting":null,"available_from":null,"available_rule":null,"target":null,"target_rule":null,"deadline":null,"expires":null,"area":null,"requires":[],"prefers":[],"recurrence":{"mode":"since_done","every_days":3},"attachments":[],"last_done_at":"2026-09-29T23:01:49.626Z","last_skip_at":null,"claim":null,"revision":2,"created_at":"2026-09-29T23:01:39.194Z","updated_at":"2026-09-29T23:01:49.626Z","created_by":{"user":"alex","agent":null}},"why":"last done just now","label":"last done just now","urgent":false,"stale":false,"snoozed_until":null,"pinned":false},"done":true}],"new_items":[],"also":[],"more_count":0,"urgent":[{"task":{"id":"mygvj5ep","seq":1,"title":"ring the vet about Milo","brief":"**Milo** needs a dental.\n\n- call before 5","next_action":"","done_means":"","owner":"alex","visibility":"household","next_actor":{"kind":"user","user":"alex"},"actor_since":"2026-09-29T23:01:39.147Z","state":"waiting","close_reason":"","closed_at":null,"waiting":{"kind":"reply","for":"vet","task_id":null,"since":"2026-09-29T23:01:39.253Z","follow_up":{"date":"2026-10-01"}},"available_from":null,"available_rule":null,"target":null,"target_rule":null,"deadline":{"date":"2026-10-01"},"expires":null,"area":"home","requires":[],"prefers":[],"recurrence":null,"attachments":[],"last_done_at":null,"last_skip_at":null,"claim":null,"revision":2,"created_at":"2026-09-29T23:01:39.147Z","updated_at":"2026-09-29T23:01:39.253Z","created_by":{"user":"alex","agent":null}},"why":"deadline tomorrow","label":"deadline tomorrow","urgent":true,"stale":false,"snoozed_until":null,"pinned":false}],"enough_until":null,"waiting_count":1,"resting_count":0,"away":null}
"""#

let taskJSON = #"""
{"task":{"id":"mygvj5ep","seq":1,"title":"ring the vet about Milo","brief":"**Milo** needs a dental.\n\n- call before 5","next_action":"","done_means":"","owner":"alex","visibility":"household","next_actor":{"kind":"user","user":"alex"},"actor_since":"2026-09-29T23:01:39.147Z","state":"waiting","close_reason":"","closed_at":null,"waiting":{"kind":"reply","for":"vet","task_id":null,"since":"2026-09-29T23:01:39.253Z","follow_up":{"date":"2026-10-01"}},"available_from":null,"available_rule":null,"target":null,"target_rule":null,"deadline":{"date":"2026-10-01"},"expires":null,"area":"home","requires":[],"prefers":[],"recurrence":null,"attachments":[],"last_done_at":null,"last_skip_at":null,"claim":null,"revision":2,"created_at":"2026-09-29T23:01:39.147Z","updated_at":"2026-09-29T23:01:39.253Z","created_by":{"user":"alex","agent":null}},"status":{"available":false,"held":"waiting","label":"deadline tomorrow","urgent":"deadline tomorrow","follow_up_due":false,"claim_lapsed":false,"routine":null,"snoozed_until":null,"pinned":false},"activity":[{"id":1,"task_id":"mygvj5ep","kind":"created","body":"","data":{},"happened_at":"2026-09-29T23:01:39.147Z","recorded_at":"2026-09-29T23:01:39.147Z","author":{"user":"alex","agent":null}},{"id":4,"task_id":"mygvj5ep","kind":"note","body":"Called, no answer","data":{"state":{"to":"waiting","from":"open"},"waiting":{"for":"vet","kind":"reply","since":"2026-09-29T23:01:39.253Z","task_id":null,"follow_up":{"date":"2026-10-01"}}},"happened_at":"2026-09-29T23:01:39.253Z","recorded_at":"2026-09-29T23:01:39.253Z","author":{"user":"alex","agent":null}}]}
"""#

@Test func decodesNow() throws {
    let now = try API.decoder.decode(NowView.self, from: Data(nowJSON.utf8))
    #expect(now.areas == ["home", "tuit"])
    #expect(now.urgent.first?.task.deadline == .date("2026-10-01"))
    #expect(now.urgent.first?.task.waiting?.for == "vet")
    #expect(now.plan.first?.item.task.recurrence?.everyDays == 3)
}

@Test func decodesTaskWithActivity() throws {
    let view = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8))
    #expect(view.task.nextActor == .user("alex"))
    #expect(view.status.urgent == "deadline tomorrow")
    #expect(view.activity?.map(\.kind).contains("note") == true)
}

@Test func editSendsOnlyChangesAndNullsClearedDates() throws {
    let body = EditBody(title: "New", deadline: "", expectedRevision: 3)
    let json = try JSONSerialization.jsonObject(with: API.encoder.encode(body)) as! [String: Any]
    #expect(json["title"] as? String == "New")
    #expect(json["deadline"] is NSNull)
    #expect(json["expected_revision"] as? Int == 3)
    #expect(json["brief"] == nil)
    #expect(json["target"] == nil)
}

@Test func snoozeSendsNullToUnsnooze() throws {
    let json = String(decoding: try API.encoder.encode(SnoozeBody(until: nil)), as: UTF8.self)
    #expect(json == #"{"until":null}"#)
}

@Test func checkpointUsesSnakeCaseKeys() throws {
    let body = CheckpointBody(note: "hi", nextAction: "call", waiting: WaitingBody(kind: "reply", for: "vet", followUp: "fri"))
    let json = try JSONSerialization.jsonObject(with: API.encoder.encode(body)) as! [String: Any]
    #expect(json["next_action"] as? String == "call")
    #expect((json["waiting"] as? [String: Any])?["follow_up"] as? String == "fri")
    #expect(json["idempotency_key"] is String)
}

@Test func captureKeepsItsOwnAreaTagOnly() {
    #expect(namesArea("#tuit fix the feed"))
    #expect(namesArea("fix the feed #Tuit"))
    #expect(!namesArea("Ask about #3"))
    #expect(!namesArea("ask about #3 today"))
    #expect(!namesArea("fix #tuit feed"))
    #expect(!namesArea("#none thing"))
    #expect(!namesArea("#tuit"))
}

@Test func calendarDatesUseTheHouseholdZone() throws {
    let saved = Household.zone
    defer { Household.zone = saved }
    let instant = try #require(ISO8601DateFormatter().date(from: "2026-10-02T20:00:00Z"))
    Household.zone = TimeZone(identifier: "Australia/Sydney")!
    #expect(Fmt.day(instant) == "2026-10-03")
    Household.zone = TimeZone(identifier: "America/Los_Angeles")!
    #expect(Fmt.day(instant) == "2026-10-02")
}

@Test func sharingUsesTheSignedInServerAndWebRoute() {
    #expect(TaskSharing.url(server: "https://tuit.example.com/", taskID: "mygvj5ep")?.absoluteString
            == "https://tuit.example.com/tasks/mygvj5ep")
    #expect(TaskSharing.url(server: "http://localhost:8080/tuit/", taskID: "mygvj5ep")?.absoluteString
            == "http://localhost:8080/tuit/tasks/mygvj5ep")
}

@Test func sharingOmitsServerCredentialsAndQuery() {
    #expect(TaskSharing.url(server: "https://user:secret@tuit.example.com/?token=secret#now", taskID: "mygvj5ep")?.absoluteString
            == "https://tuit.example.com/tasks/mygvj5ep")
    #expect(TaskSharing.url(server: "tuit://tasks", taskID: "mygvj5ep") == nil)
    #expect(TaskSharing.url(server: "", taskID: "mygvj5ep") == nil)
}

@Test func meListsAgentsAndToleratesOlderServers() throws {
    let current = #"{"user":{"id":"alex","name":"Alex"},"agent":null,"can_write":true,"household":[{"id":"alex","name":"Alex"}],"agents":["family-assistant","setup"],"timezone":"Australia/Sydney"}"#
    #expect(try API.decoder.decode(Me.self, from: Data(current.utf8)).agents == ["family-assistant", "setup"])
    let older = #"{"user":{"id":"alex","name":"Alex"},"agent":null,"can_write":true,"household":[{"id":"alex","name":"Alex"}]}"#
    #expect(try API.decoder.decode(Me.self, from: Data(older.utf8)).agents == nil)
}

@Test func decodesNowAreaOtherCountAndToleratesOlderServers() throws {
    let older = try API.decoder.decode(NowView.self, from: Data(nowJSON.utf8))
    #expect(older.areaOtherCount == nil)
    #expect(older.otherCountInArea == 0)

    let narrowed = #"""
    {"date":"2026-09-30","area":"cluster","area_hidden":true,"area_other_count":3,"areas":["cluster","home"],"plan":[],"new_items":[],"also":[],"more_count":0,"urgent":[],"enough_until":null,"waiting_count":0,"resting_count":0,"away":null}
    """#
    let now = try API.decoder.decode(NowView.self, from: Data(narrowed.utf8))
    #expect(now.area == "cluster")
    #expect(now.areaHidden == true)
    #expect(now.otherCountInArea == 3)
}

@Test func decodesBrowseViewWithActiveAndClosedItems() throws {
    let view = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8))
    var done = view.task
    done.id = "done1234"
    done.state = "done"
    done.closedAt = "2026-09-30T01:00:00Z"
    let payload = BrowseView(
        state: "all",
        area: "home",
        q: "vet",
        items: [
            BrowseItem(task: view.task, status: view.status),
            BrowseItem(task: done, status: nil),
        ],
        total: 5,
        moreCount: 3,
        areas: ["home", "security"],
        hasNoArea: true
    )
    let encoded = try API.encoder.encode(payload)
    let decoded = try API.decoder.decode(BrowseView.self, from: encoded)
    #expect(decoded.state == "all")
    #expect(decoded.area == "home")
    #expect(decoded.total == 5)
    #expect(decoded.moreCount == 3)
    #expect(decoded.areas == ["home", "security"])
    #expect(decoded.hasNoArea == true)
    #expect(decoded.items.count == 2)
    #expect(decoded.items[0].status?.urgent == "deadline tomorrow")
    #expect(decoded.items[1].status == nil)
}

@Test func taskListFiltersByStateAndAreaIncludingNone() throws {
    let base = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8)).task
    var openHome = base
    openHome.id = "open-home"
    openHome.state = "open"
    openHome.area = "home"
    var doneSec = base
    doneSec.id = "done-sec"
    doneSec.state = "done"
    doneSec.area = "security"
    var untagged = base
    untagged.id = "untagged"
    untagged.state = "open"
    untagged.area = nil

    let list = TaskList(tasks: [base, openHome, doneSec, untagged])
    #expect(list.matching(state: "active", area: nil).map(\.id) == [base.id, "open-home", "untagged"])
    #expect(list.matching(state: "closed", area: nil).map(\.id) == ["done-sec"])
    #expect(list.matching(state: "all", area: nil).count == 4)
    #expect(list.matching(state: "open", area: "#Home").map(\.id) == ["open-home"])
    #expect(list.matching(state: "active", area: "none").map(\.id) == ["untagged"])
    #expect(list.matching(state: "closed", area: "security").map(\.id) == ["done-sec"])
}

@Test @MainActor func appNavigationBrowseTasksResetsFilterAndSwitchesTab() {
    let nav = AppNavigation()
    nav.tasksPath = ["old-task"]
    nav.tasksExplicitState = .closed
    nav.tasksQuery = "old search"
    let beforeTick = nav.tasksBrowseTick

    nav.browseTasks(area: "#Security")

    #expect(nav.tab == "tasks")
    #expect(nav.tasksArea == "security")
    #expect(nav.tasksExplicitState == nil)
    #expect(nav.tasksQuery.isEmpty)
    #expect(nav.tasksPath.isEmpty)
    #expect(nav.tasksBrowseTick == beforeTick + 1)
}

@Test func deepLinkParsesUniversalLinksForSignedInServer() throws {
    let server = "https://tuit.andrewgarrett.dev"
    let parse: (String) throws -> DeepLink? = { raw in
        DeepLink.parse(try #require(URL(string: raw)), serverURL: server)
    }

    #expect(try parse("https://tuit.andrewgarrett.dev") == .now(area: nil))
    #expect(try parse("https://tuit.andrewgarrett.dev/") == .now(area: nil))
    #expect(try parse("https://TUIT.ANDREWGARRETT.DEV/?area=%23Home") == .now(area: "home"))
    #expect(try parse("https://tuit.andrewgarrett.dev/tasks/mygvj5ep") == .task("mygvj5ep"))
    #expect(try parse("https://tuit.andrewgarrett.dev/tasks/mygvj5ep/?all=1#history") == .task("mygvj5ep"))
    #expect(try parse("https://tuit.andrewgarrett.dev/tasks") == .tasks(area: nil, state: nil, query: ""))
    #expect(try parse("https://tuit.andrewgarrett.dev/tasks/") == .tasks(area: nil, state: nil, query: ""))
    #expect(
        try parse("https://tuit.andrewgarrett.dev/tasks?area=Home&state=waiting&q=vet")
            == .tasks(area: "home", state: .waiting, query: "vet")
    )
    #expect(
        try parse("https://tuit.andrewgarrett.dev/search?q=Milo&state=closed")
            == .tasks(area: nil, state: .closed, query: "Milo")
    )
    #expect(
        try parse("https://tuit.andrewgarrett.dev/tasks?state=done")
            == .tasks(area: nil, state: .done, query: "")
    )
    #expect(
        try parse("https://tuit.andrewgarrett.dev/tasks?state=expired")
            == .tasks(area: nil, state: .expired, query: "")
    )
    #expect(
        try parse("https://tuit.andrewgarrett.dev/tasks?state=shelved")
            == .tasks(area: nil, state: .shelved, query: "")
    )

    // Web-only routes, auth callback, wrong host/scheme/port stay nil so Safari handles them.
    #expect(try parse("https://tuit.andrewgarrett.dev/tasks/mygvj5ep/inspect") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/settings") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/settings/notifications") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/queues") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/queues/open") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/feed") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/.well-known/app-auth-callback?code=abc") == nil)
    #expect(try parse("https://other.example.com/tasks/mygvj5ep") == nil)
    #expect(try parse("http://tuit.andrewgarrett.dev/tasks/mygvj5ep") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev:8443/tasks/mygvj5ep") == nil)
    #expect(try parse("https://tuit.andrewgarrett.dev/tasks/foo%2Fbar") == nil)

    // Subpath-hosted dev server.
    #expect(
        DeepLink.parse(
            try #require(URL(string: "http://localhost:8080/tuit/tasks/mygvj5ep")),
            serverURL: "http://localhost:8080/tuit/"
        ) == .task("mygvj5ep")
    )
}

@Test func deepLinkParsesCustomSchemeURLs() throws {
    let server = "https://tuit.andrewgarrett.dev"
    let parse: (String) throws -> DeepLink? = { raw in
        DeepLink.parse(try #require(URL(string: raw)), serverURL: server)
    }

    #expect(try parse("tuit://tasks/mygvj5ep") == .task("mygvj5ep"))
    #expect(try parse("tuit://tasks?area=home") == .tasks(area: "home", state: nil, query: ""))
    #expect(try parse("tuit://tasks") == .tasks(area: nil, state: nil, query: ""))
    #expect(try parse("tuit://now?area=home") == .now(area: "home"))
    #expect(try parse("tuit://capture?area=home") == .capture(area: "home"))
    #expect(try parse("tuit://tasks/mygvj5ep/inspect") == nil)
}

@Test @MainActor func appNavigationOpensUniversalLinksAndPushesInAppLinks() throws {
    let nav = AppNavigation()
    let server = "https://tuit.andrewgarrett.dev"

    let openedTask = nav.open(
        url: try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks/task1")),
        serverURL: server
    )
    #expect(openedTask)
    #expect(nav.tab == "now")
    #expect(nav.nowPath == ["task1"])

    let openedTasks = nav.open(
        url: try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks?area=home&state=waiting&q=vet")),
        serverURL: server
    )
    #expect(openedTasks)
    #expect(nav.tab == "tasks")
    #expect(nav.tasksArea == "home")
    #expect(nav.tasksExplicitState == .waiting)
    #expect(nav.tasksQuery == "vet")

    // In-app task links push onto the current tab's stack without duplicating the top task.
    #expect(nav.open(
        url: try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks/task1")),
        serverURL: server,
        pushInCurrentTab: true
    ))
    #expect(nav.open(
        url: try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks/task2")),
        serverURL: server,
        pushInCurrentTab: true
    ))
    #expect(nav.open(
        url: try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks/task2")),
        serverURL: server,
        pushInCurrentTab: true
    ))
    #expect(nav.tab == "tasks")
    #expect(nav.tasksPath == ["task1", "task2"])

    // Web-only link is not intercepted.
    #expect(!nav.open(
        url: try #require(URL(string: "https://tuit.andrewgarrett.dev/settings")),
        serverURL: server
    ))
    #expect(nav.tab == "tasks")
    #expect(nav.tasksPath == ["task1", "task2"])
}

@Test func markdownParserHandlesBlocksListsCodeTablesAndDetails() {
    let md = """
    **Status:** Backup failing.

    ## Options
    - [x] Verify data is intact
    - [ ] Silence `KubeJobFailed` for `daily-backup`
      - Nested detail
    1. First step
    2. Second step

    > Lock contention on `locks/*.lck`

    ```
    backupstore/volumes/.../locks/*.lck
    longhorn_backup_*
    ```

    | Option | Risk |
    | --- | --- |
    | Alert on age | Low |

    ---

    <details>
    <summary>Raw errors</summary>

    - Timeout waiting for backup

    </details>
    """

    let blocks = MarkdownParser.parse(md)
    #expect(blocks == [
        .paragraph("**Status:** Backup failing."),
        .heading(level: 2, text: "Options"),
        .list([
            MarkdownListItem(indent: 0, marker: .task(done: true), text: "Verify data is intact"),
            MarkdownListItem(indent: 0, marker: .task(done: false), text: "Silence `KubeJobFailed` for `daily-backup`"),
            MarkdownListItem(indent: 1, marker: .bullet, text: "Nested detail"),
            MarkdownListItem(indent: 0, marker: .ordered("1."), text: "First step"),
            MarkdownListItem(indent: 0, marker: .ordered("2."), text: "Second step"),
        ]),
        .blockquote("Lock contention on `locks/*.lck`"),
        .codeBlock("backupstore/volumes/.../locks/*.lck\nlonghorn_backup_*"),
        .table(headers: ["Option", "Risk"], rows: [["Alert on age", "Low"]]),
        .divider,
        .details(summary: "Raw errors", body: [
            .list([MarkdownListItem(indent: 0, marker: .bullet, text: "Timeout waiting for backup")]),
        ]),
    ])
}

@Test func markdownTablePreservesEscapedAndCodeSpanPipes() {
    let md = #"""
    | Command | Result |
    | --- | --- |
    | `echo a | b` | ok \| fine |
    """#
    #expect(MarkdownParser.parse(md) == [
        .table(
            headers: ["Command", "Result"],
            rows: [["`echo a | b`", "ok | fine"]]
        ),
    ])
}

@Test func decodesAndEncodesQuestionBodies() throws {
    let withQuestion = taskJSON.replacingOccurrences(
        of: #""attachments":[]"#,
        with: #""attachments":[],"question":{"prompt":"Book 10am or wait?","options":[{"label":"Book 10am","description":"$180","recommended":true},{"label":"Wait"}],"return_to":{"kind":"agent","agent":"claude"},"asked_at":"2026-09-29T23:02:00.000Z","asked_by":{"user":"alex","agent":"claude"}}"#
    )
    let view = try API.decoder.decode(TaskView.self, from: Data(withQuestion.utf8))
    #expect(view.task.question?.prompt == "Book 10am or wait?")
    #expect(view.task.question?.options.count == 2)
    #expect(view.task.question?.options.first?.recommended == true)
    #expect(view.task.question?.returnTo == .agent("claude"))

    let older = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8))
    #expect(older.task.question == nil)

    let askData = try API.encoder.encode(AskQuestionBody(to: "alex", prompt: "Thai or pizza?", options: ["Thai", "Pizza"], expectedRevision: 2))
    let askJson = try JSONSerialization.jsonObject(with: askData) as! [String: Any]
    #expect(askJson["expected_revision"] as? Int == 2)
    #expect(askJson["idempotency_key"] is String)
    #expect(API.canQueue("POST", "/tasks/abc/question", askData))

    let answerData = try API.encoder.encode(AnswerQuestionBody(answer: "Book 10am", note: "Thanks", expectedRevision: 3))
    let answerJson = try JSONSerialization.jsonObject(with: answerData) as! [String: Any]
    #expect(answerJson["answer"] as? String == "Book 10am")
    #expect(answerJson["expected_revision"] as? Int == 3)
    #expect(answerJson["idempotency_key"] is String)
    #expect(API.canQueue("POST", "/tasks/abc/answer", answerData))
}

@Test func decodesPartsParentRefAndEncodesPartCapture() throws {
    let baseTask = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8)).task
    var child = baseTask
    child.id = "part1234"
    child.title = "book the Eurostar"
    child.state = "open"
    child.parentId = baseTask.id
    child.parentTitle = baseTask.title
    child.parentDeadline = .date("2026-10-01")
    child.waiting = nil

    let parentPayload = #"""
    {"task":{"id":"trip1234","seq":10,"title":"Europe trip booked","brief":"","next_action":"","done_means":"","owner":"alex","visibility":"household","next_actor":{"kind":"user","user":"alex"},"actor_since":"2026-09-29T23:01:39.147Z","state":"open","close_reason":"","closed_at":null,"waiting":null,"available_from":null,"available_rule":null,"target":null,"target_rule":null,"deadline":{"date":"2026-10-01"},"expires":null,"area":"travel","requires":[],"prefers":[],"recurrence":null,"attachments":[],"parent_id":null,"open_parts":1,"last_done_at":null,"last_skip_at":null,"claim":null,"revision":1,"created_at":"2026-09-29T23:01:39.147Z","updated_at":"2026-09-29T23:01:39.147Z","created_by":{"user":"alex","agent":null}},"status":{"available":false,"held":"1 part still open","label":"deadline tomorrow","urgent":null,"follow_up_due":false,"claim_lapsed":false,"routine":null,"snoozed_until":null,"pinned":false},"parts":[{"id":"part1234","seq":11,"title":"book the Eurostar","brief":"","next_action":"check times","done_means":"","owner":"alex","visibility":"household","next_actor":{"kind":"user","user":"alex"},"actor_since":"2026-09-29T23:01:39.147Z","state":"open","close_reason":"","closed_at":null,"waiting":null,"available_from":null,"available_rule":null,"target":null,"target_rule":null,"deadline":null,"expires":null,"area":"travel","requires":[],"prefers":[],"recurrence":null,"attachments":[],"parent_id":"trip1234","parent_title":"Europe trip booked","parent_deadline":{"date":"2026-10-01"},"last_done_at":null,"last_skip_at":null,"claim":null,"revision":1,"created_at":"2026-09-29T23:01:39.147Z","updated_at":"2026-09-29T23:01:39.147Z","created_by":{"user":"alex","agent":null}}],"part_of":null,"activity":[]}
    """#
    let parentView = try API.decoder.decode(TaskView.self, from: Data(parentPayload.utf8))
    #expect(parentView.task.openPartCount == 1)
    #expect(parentView.partOf == nil)
    #expect(parentView.parts?.count == 1)
    #expect(parentView.parts?.first?.id == "part1234")
    #expect(parentView.parts?.first?.parentId == "trip1234")
    #expect(parentView.parts?.first?.parentTitle == "Europe trip booked")
    #expect(parentView.parts?.first?.parentDeadline == .date("2026-10-01"))

    let childPayload = parentPayload.replacingOccurrences(
        of: #""part_of":null"#,
        with: #""part_of":{"id":"trip1234","title":"Europe trip booked","state":"open"}"#
    )
    let childView = try API.decoder.decode(TaskView.self, from: Data(childPayload.utf8))
    #expect(childView.partOf == TaskRef(id: "trip1234", title: "Europe trip booked", state: "open"))

    // Older payloads without parts or part_of still decode cleanly.
    let older = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8))
    #expect(older.parts == nil)
    #expect(older.partOf == nil)
    #expect(older.task.parentId == nil)

    // CaptureBody omits parent_id for standalone captures and includes it for parts.
    let plainData = try API.encoder.encode(CaptureBody(title: "standalone"))
    let plainJson = try JSONSerialization.jsonObject(with: plainData) as! [String: Any]
    #expect(plainJson["parent_id"] == nil)

    let partData = try API.encoder.encode(CaptureBody(title: "book the Eurostar", parentId: "trip1234"))
    let partJson = try JSONSerialization.jsonObject(with: partData) as! [String: Any]
    #expect(partJson["title"] as? String == "book the Eurostar")
    #expect(partJson["parent_id"] as? String == "trip1234")
    #expect(partJson["idempotency_key"] is String)
    #expect(API.canQueue("POST", "/tasks", partData))
}

@Test func browseAreaFilterTogglesOnOffAndParsesDeepLinks() throws {
    let all = ["home", "security", "tuit"]
    let hidden: Set<String> = ["security"]

    // Default turns on visible areas + No area, leaves hidden-by-default off.
    let def = BrowseAreaFilter.default
    #expect(def.selectedAreas(allAreas: all, hasNoArea: true, hiddenByDefault: hidden) == ["home", "tuit", "none"])
    #expect(def.matches(area: "home", hiddenByDefault: hidden))
    #expect(def.matches(area: nil, hiddenByDefault: hidden))
    #expect(!def.matches(area: "security", hiddenByDefault: hidden))

    // Toggling off #tuit yields "all except #tuit".
    let noTuit = def.toggling("tuit", hiddenByDefault: hidden, allAreas: all, hasNoArea: true)
    #expect(noTuit == .delta(include: [], exclude: ["tuit"]))
    #expect(noTuit.queryParams() == ["exclude_area": "tuit"])
    #expect(noTuit.matches(area: "home", hiddenByDefault: hidden))
    #expect(!noTuit.matches(area: "tuit", hiddenByDefault: hidden))
    #expect(!noTuit.matches(area: "security", hiddenByDefault: hidden))

    // Toggling hidden #security on adds it alongside the rest.
    let withSec = noTuit.toggling("security", hiddenByDefault: hidden, allAreas: all, hasNoArea: true)
    #expect(withSec == .delta(include: ["security"], exclude: ["tuit"]))
    #expect(withSec.queryParams() == ["include_area": "security", "exclude_area": "tuit"])
    #expect(withSec.matches(area: "security", hiddenByDefault: hidden))

    // Explicit single area + toggling another area + toggling everything off.
    let onlySec = BrowseAreaFilter.only(["security"])
    let secAndHome = onlySec.toggling("home", hiddenByDefault: hidden, allAreas: all, hasNoArea: true)
    #expect(secAndHome == .only(["home", "security"]))
    #expect(secAndHome.queryParams() == ["area": "home,security"])
    let empty = onlySec.toggling("security", hiddenByDefault: hidden, allAreas: all, hasNoArea: true)
    #expect(empty == .only([]))
    #expect(empty.queryParams() == ["area": "-"])

    // Deep link parsing for delta and multi-area URLs.
    let server = "https://tuit.andrewgarrett.dev"
    let deltaLink = DeepLink.parse(
        try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks?include_area=security&exclude_area=tuit")),
        serverURL: server
    )
    #expect(deltaLink == .tasks(areaFilter: .delta(include: ["security"], exclude: ["tuit"]), state: nil, query: ""))
    let multiLink = DeepLink.parse(
        try #require(URL(string: "https://tuit.andrewgarrett.dev/tasks?area=home,security")),
        serverURL: server
    )
    #expect(multiLink == .tasks(areaFilter: .only(["home", "security"]), state: nil, query: ""))
}

@Test func setAreaBodyEncodesExplicitNullWhenClearingUserOverride() throws {
    let data = try API.encoder.encode(SetAreaBody(hiddenByDefault: nil, scope: "user"))
    let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    #expect(json["hidden_by_default"] is NSNull)
    #expect(json["scope"] as? String == "user")
}

@Test func plainTextExportFormatsFullTaskAndMatchesHouseholdTimezone() throws {
    let payload = #"""
    {
      "task": {
        "id": "mygvj5ep",
        "seq": 1,
        "title": "Ring the vet about Milo",
        "brief": "**Milo** needs a dental.\n\n- call before 5",
        "next_action": "Call before 5pm",
        "done_means": "Dental appointment confirmed",
        "owner": "alex",
        "visibility": "private",
        "next_actor": {"kind": "user", "user": "alex"},
        "actor_since": "2026-09-29T23:01:39.147Z",
        "state": "waiting",
        "close_reason": "",
        "closed_at": null,
        "waiting": {
          "kind": "reply",
          "for": "vet",
          "task_id": null,
          "since": "2026-09-29T23:15:00.000Z",
          "follow_up": {"date": "2026-10-01"}
        },
        "available_from": {"date": "2026-09-30"},
        "available_rule": null,
        "target": {"date": "2026-10-01"},
        "target_rule": null,
        "deadline": {"at": "2026-10-02T07:00:00.000Z"},
        "expires": {"date": "2026-10-10"},
        "area": "home",
        "parent_id": "trip1234",
        "merged_into": null,
        "external_keys": {"z_key": "last", "a_key": "first"},
        "requires": ["phone", "business_hours"],
        "prefers": ["morning"],
        "recurrence": {"mode": "after_completion", "every_days": 90},
        "attachments": [
          {
            "id": "att1",
            "url": "https://drive.google.com/file/d/123",
            "title": "Vet estimate",
            "mime_type": "application/pdf",
            "added_at": "2026-09-29T23:05:00.000Z"
          },
          {
            "id": "att2",
            "url": "https://example.com/clinic",
            "title": "https://example.com/clinic",
            "mime_type": "",
            "added_at": "2026-09-29T23:06:00.000Z"
          }
        ],
        "question": {
          "prompt": "Book 10am or wait for a second quote?",
          "options": [
            {"label": "Book 10am", "description": "$180", "recommended": true},
            {"label": "Wait"}
          ],
          "return_to": {"kind": "agent", "agent": "claude"},
          "asked_at": "2026-09-30T00:05:00.000Z",
          "asked_by": {"user": "alex", "agent": "claude"}
        },
        "last_done_at": "2026-07-01T00:00:00.000Z",
        "last_skip_at": null,
        "claim": {
          "id": "c1",
          "agent": "claude",
          "user": "alex",
          "expires_at": "2026-09-30T02:00:00.000Z",
          "side_effects": true
        },
        "revision": 4,
        "created_at": "2026-09-29T23:01:39.147Z",
        "updated_at": "2026-09-30T00:05:00.000Z",
        "created_by": {"user": "alex", "agent": null}
      },
      "status": {
        "available": false,
        "held": "waiting",
        "label": "deadline tomorrow",
        "urgent": "deadline tomorrow",
        "follow_up_due": false,
        "claim_lapsed": false,
        "routine": {"due_at": "2026-09-29T00:00:00.000Z", "stale": false, "label": "due yesterday"},
        "snoozed_until": "2026-10-01T22:00:00.000Z",
        "priority": "P0",
        "pinned": true
      },
      "parts": [
        {
          "id": "part0001",
          "title": "Find vet phone number",
          "brief": "",
          "next_action": "",
          "done_means": "",
          "owner": "alex",
          "visibility": "household",
          "next_actor": {"kind": "user", "user": "alex"},
          "actor_since": "2026-09-29T23:01:39.147Z",
          "state": "done",
          "close_reason": "",
          "closed_at": "2026-09-30T00:00:00.000Z",
          "waiting": null,
          "available_from": null,
          "target": null,
          "deadline": null,
          "expires": null,
          "area": "home",
          "requires": [],
          "prefers": [],
          "recurrence": null,
          "attachments": [],
          "last_done_at": null,
          "last_skip_at": null,
          "claim": null,
          "revision": 2,
          "created_at": "2026-09-29T23:01:39.147Z",
          "updated_at": "2026-09-30T00:00:00.000Z",
          "created_by": {"user": "alex", "agent": null}
        },
        {
          "id": "part0002",
          "title": "Check pet insurance cover",
          "brief": "",
          "next_action": "Check policy PDF",
          "done_means": "",
          "owner": "alex",
          "visibility": "household",
          "next_actor": {"kind": "user", "user": "sam"},
          "actor_since": "2026-09-29T23:01:39.147Z",
          "state": "open",
          "close_reason": "",
          "closed_at": null,
          "waiting": null,
          "available_from": null,
          "target": null,
          "deadline": null,
          "expires": null,
          "area": "home",
          "requires": [],
          "prefers": [],
          "recurrence": null,
          "attachments": [],
          "last_done_at": null,
          "last_skip_at": null,
          "claim": null,
          "revision": 1,
          "created_at": "2026-09-29T23:01:39.147Z",
          "updated_at": "2026-09-29T23:01:39.147Z",
          "created_by": {"user": "alex", "agent": null}
        }
      ],
      "part_of": {"id": "trip1234", "title": "Prepare for trip", "state": "open"},
      "merged_into_task": null,
      "merged_from": [{"id": "old12345", "title": "Call vet clinic", "state": "expired"}],
      "waiting_on_this": [{"id": "carr1234", "title": "Buy pet carrier", "state": "waiting"}],
      "activity": [
        {
          "id": 1,
          "task_id": "mygvj5ep",
          "kind": "created",
          "body": "",
          "data": {},
          "happened_at": "2026-09-29T23:01:39.147Z",
          "recorded_at": "2026-09-29T23:01:39.147Z",
          "author": {"user": "alex", "agent": null}
        },
        {
          "id": 2,
          "task_id": "mygvj5ep",
          "kind": "note",
          "body": "Called, no answer",
          "data": {"state": {"from": "open", "to": "waiting"}, "waiting": {"for": "vet"}},
          "happened_at": "2026-09-29T23:15:00.000Z",
          "recorded_at": "2026-09-29T23:15:00.000Z",
          "author": {"user": "alex", "agent": null}
        },
        {
          "id": 3,
          "task_id": "mygvj5ep",
          "kind": "research",
          "body": "Found two nearby vets.",
          "data": {"handed_to": {"kind": "user", "user": "alex"}},
          "happened_at": "2026-09-30T00:00:00.000Z",
          "recorded_at": "2026-09-30T00:00:00.000Z",
          "author": {"user": "alex", "agent": "claude"}
        }
      ]
    }
    """#

    let view = try API.decoder.decode(TaskView.self, from: Data(payload.utf8))
    let names = ["alex": "Alex", "sam": "Sam"]
    let sydney = try #require(TimeZone(identifier: "Australia/Sydney"))
    let out = TaskSharing.plainText(
        view,
        server: "https://tuit.example.com/",
        userName: { names[$0] ?? $0 },
        zone: sydney
    )

    #expect(out.contains("# Ring the vet about Milo"))
    #expect(out.contains("ID: mygvj5ep (rev 4)"))
    #expect(out.contains("URL: https://tuit.example.com/tasks/mygvj5ep"))
    #expect(out.contains("State: waiting"))
    #expect(out.contains("Area: #home"))
    #expect(out.contains("Visibility: private"))
    #expect(out.contains("Priority: P0"))
    #expect(out.contains("Status: deadline tomorrow"))
    #expect(out.contains("Snoozed until: 2026-10-02 08:00 +10:00"))
    #expect(out.contains("Next: Alex — Call before 5pm"))
    #expect(out.contains("Owner: Alex"))
    #expect(out.contains("Done means: Dental appointment confirmed"))
    #expect(out.contains("Waiting: for vet (since 2026-09-30 09:15 +10:00; follow up 2026-10-01 (all day))"))
    #expect(out.contains("Part of: Prepare for trip (trip1234)"))
    #expect(out.contains("Merged from: Call vet clinic (old12345)"))
    #expect(out.contains("Waiting on this: Buy pet carrier (carr1234)"))
    #expect(out.contains("Routine: every 90 days after completion (last done 2026-07-01 10:00 +10:00 · due yesterday)"))
    #expect(out.contains("Requires: phone, business_hours"))
    #expect(out.contains("Prefers: morning"))
    #expect(out.contains("Available from: 2026-09-30 (all day)"))
    #expect(out.contains("Target: 2026-10-01 (all day)"))
    #expect(out.contains("Deadline: 2026-10-02 17:00 +10:00"))
    #expect(out.contains("Expires: 2026-10-10 (all day)"))
    #expect(out.contains("Claim: agent:claude until 2026-09-30 12:00 +10:00 (side effects)"))
    #expect(out.contains("External keys:\n- a_key: first\n- z_key: last"))
    #expect(out.contains("## Question\n\nBook 10am or wait for a second quote?\nReturns to: agent:claude\n\nOptions:\n- Book 10am (recommended) — $180\n- Wait"))
    #expect(out.contains("## Brief\n\n**Milo** needs a dental.\n\n- call before 5"))
    #expect(out.contains("## Parts\n\n- [x] Find vet phone number (part0001, done)\n- [ ] Check pet insurance cover (part0002, open, next: Sam — Check policy PDF)"))
    #expect(out.contains("## Attachments\n\n- Vet estimate: https://drive.google.com/file/d/123\n- https://example.com/clinic"))
    #expect(out.contains("### 2026-09-30 09:01 +10:00 · Alex · created"))
    #expect(out.contains("### 2026-09-30 09:15 +10:00 · Alex · note (waiting for vet)\nCalled, no answer"))
    #expect(out.contains("### 2026-09-30 10:00 +10:00 · agent:claude (for Alex) · research (handed to Alex)\nFound two nearby vets."))
}

@Test func plainTextExportOmitsURLForUnsyncedCapturesAndFormatsUTCWithNumericOffset() throws {
    var view = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8))
    view.task.id = "local-123"
    view.task.state = "done"
    view.task.closedAt = "2026-10-01T04:30:00.000Z"
    view.task.closeReason = "Done locally"
    view.task.waiting = nil
    view.task.area = nil
    view.task.deadline = nil
    view.task.brief = ""
    view.activity = []

    let out = TaskSharing.plainText(
        view,
        server: "https://tuit.example.com",
        userName: { $0 == "alex" ? "Alex" : $0 },
        zone: TimeZone(secondsFromGMT: 0)!
    )

    #expect(!out.contains("URL:"))
    #expect(out.contains("State: done (closed 2026-10-01 04:30 +00:00 — Done locally)"))
    #expect(!out.contains("\nNext:"))
    #expect(out.contains("Created: 2026-09-29 23:01 +00:00 by Alex"))
}

@Test func markdownSegmentsCoalesceMultiParagraphProseForContinuousSelection() {
    let md = """
    First paragraph with **bold** and `code`.

    ## Section heading

    Second paragraph with a [link](https://example.com).

    - Bullet one
    - [x] Done item
    1. Numbered item

    > Quoted detail

    ```
    echo hello
    ```

    | Col | Val |
    | --- | --- |
    | A | 1 |

    Trailing paragraph after table.

    <details>
    <summary>More</summary>

    Inside details.

    </details>
    """

    let blocks = MarkdownParser.parse(md)
    let segments = MarkdownSegment.group(blocks)
    #expect(segments.count == 4)

    guard case .prose(let leadingProse) = segments[0] else {
        Issue.record("Expected leading prose segment")
        return
    }
    #expect(leadingProse.count == 6)

    let attr = MarkdownAttributedBuilder.build(blocks: leadingProse)
    let text = attr.string
    #expect(text.contains("First paragraph with bold and code."))
    #expect(text.contains("Section heading"))
    #expect(text.contains("Second paragraph with a link."))
    #expect(text.contains("•\tBullet one"))
    #expect(text.contains("☑\tDone item"))
    #expect(text.contains("1.\tNumbered item"))
    #expect(text.contains("Quoted detail"))
    #expect(text.contains("echo hello"))

    // Link attribute is preserved in the combined NSAttributedString.
    let linkRange = (text as NSString).range(of: "link")
    #expect(linkRange.location != NSNotFound)
    #expect(attr.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL == URL(string: "https://example.com"))

    if case .table = segments[1] {} else { Issue.record("Expected table segment") }
    if case .prose(let trailing) = segments[2] {
        #expect(trailing == [.paragraph("Trailing paragraph after table.")])
    } else {
        Issue.record("Expected trailing prose segment")
    }
    if case .details(let summary, _) = segments[3] {
        #expect(summary == "More")
    } else {
        Issue.record("Expected details segment")
    }
}
