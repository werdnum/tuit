import Foundation
import Testing
@testable import Tuit

/// What a saved change looks like before it syncs, and what happens when the task moved on.
@Suite(.serialized) @MainActor
struct OfflineMergeTests {
    private let id = "mygvj5ep"

    private func task(_ change: (inout TaskItem) -> Void = { _ in }) throws -> TaskItem {
        var task = try API.decoder.decode(TaskView.self, from: Data(taskJSON.utf8)).task
        task.state = "open"
        task.waiting = nil
        change(&task)
        return task
    }

    private func reply(_ task: TaskItem) throws -> Data {
        try API.encoder.encode(TaskView(task: task, status: .unknown))
    }

    private func now(_ tasks: [TaskItem], plan: Bool = true) -> NowView {
        let items = tasks.map { QueueItem(task: $0, why: "", label: "", urgent: false, stale: false, snoozedUntil: nil, pinned: false) }
        return NowView(
            date: "2026-09-30", areas: [], plan: plan ? items.map { .init(item: $0, done: false) } : [],
            newItems: [], also: plan ? [] : items, moreCount: 0, urgent: [], waitingCount: 0, restingCount: 0
        )
    }

    /// A store that has saved `tasks` the way the app does: Now, the full list and each detail.
    private func store(_ tasks: [TaskItem]) throws -> OfflineStore {
        let store = OfflineStore(server: "one", file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        try store.save(Data(#"{"user":{"id":"alex","name":"Alex"},"can_write":true,"household":[]}"#.utf8), path: "/me")
        try store.save(API.encoder.encode(TaskList(tasks: tasks)), path: "/tasks")
        try store.save(API.encoder.encode(now(tasks)), path: "/now")
        for task in tasks { try store.save(reply(task), path: "/tasks/" + task.id) }
        return store
    }

    private func add<B: Encodable>(_ store: OfflineStore, _ method: String, _ path: String, _ body: B) throws {
        _ = try store.enqueue(method: method, path: path, body: API.encoder.encode(body))
    }

    private func read<T: Decodable>(_ store: OfflineStore, _ path: String, _ query: [String: String] = [:]) throws -> T {
        try API.decoder.decode(T.self, from: #require(store.cached(path, query: query)))
    }

    @Test func doneTwiceFromStaleScreensStillSyncsEverythingAfterIt() async throws {
        let open = try task()
        let store = try store([open])
        defer { store.clear() }
        // The first tap landed; the second came from a screen that still showed it open.
        try add(store, "POST", "/tasks/\(id)/complete", CompleteBody(expectedRevision: open.revision))
        try add(store, "POST", "/tasks", CaptureBody(title: "After it"))
        let done = try task { $0.state = "done"; $0.revision += 3 }
        var sent: [String] = []
        try await store.sync { item in
            sent.append(item.path)
            if item.operation == .complete { throw APIError.conflict("Revision changed", current: done) }
            return try reply(task { $0.id = "captured" })
        }
        #expect(sent == ["/tasks/\(id)/complete", "/tasks"])
        #expect(store.pending.isEmpty)
        let saved: TaskView = try read(store, "/tasks/" + id)
        #expect(saved.task.state == "done")
    }

    @Test func doneShowsEverywhereBeforeItSyncsAndStaysAfter() async throws {
        let open = try task()
        let store = try store([open])
        defer { store.clear() }
        try add(store, "POST", "/tasks/\(id)/complete", CompleteBody(expectedRevision: open.revision))
        func check() throws {
            let detail: TaskView = try read(store, "/tasks/" + id)
            #expect(detail.task.state == "done")
            let now: NowView = try read(store, "/now")
            #expect(now.plan.map(\.done) == [true])
            let active: BrowseView = try read(store, "/browse")
            #expect(active.items.isEmpty)
            #expect(active.total == 0)
            let closed: BrowseView = try read(store, "/browse", ["state": "closed"])
            #expect(closed.items.map(\.id) == [id])
        }
        try check()
        // The revision stays the server's until it answers.
        let detail: TaskView = try read(store, "/tasks/" + id)
        #expect(detail.task.revision == open.revision)
        #expect(detail.activity?.last?.kind == "completion")
        try await store.sync { _ in try reply(task { $0.state = "done"; $0.revision += 1 }) }
        #expect(store.pending.isEmpty)
        try check()
    }

    @Test func editsToDifferentFieldsMerge() async throws {
        let open = try task()
        let store = try store([open])
        defer { store.clear() }
        let edit = EditBody(title: "Mine", expectedRevision: open.revision)
        try add(store, "PATCH", "/tasks/" + id, edit)
        let theirs = try task { $0.brief = "Theirs"; $0.revision = 9 }
        var revisions: [Int?] = []
        try await store.sync { item in
            revisions.append(item.expectedRevision)
            #expect(item.json["idempotency_key"] as? String == edit.idempotencyKey)
            if item.expectedRevision != 9 { throw APIError.conflict("Revision changed", current: theirs) }
            return try reply(task { $0.title = "Mine"; $0.brief = "Theirs"; $0.revision = 10 })
        }
        #expect(revisions == [open.revision, 9])
        #expect(store.pending.isEmpty)
    }

    private func clash() async throws -> OfflineStore {
        let open = try task()
        let store = try store([open])
        try add(store, "PATCH", "/tasks/" + id, EditBody(title: "Mine", brief: "Only mine", expectedRevision: open.revision))
        try await store.sync { _ in throw APIError.conflict("Revision changed", current: try task { $0.title = "Theirs"; $0.revision = 9 }) }
        #expect(store.pending.first?.conflict?.fields == ["title"])
        #expect(store.pending.first?.problem?.contains("title") == true)
        // While it waits for a choice, the task shows as it really is.
        let shown: TaskView = try read(store, "/tasks/" + id)
        #expect(shown.task.title == "Theirs")
        try await store.sync { _ in Issue.record("Sent without a choice"); return Data() }
        return store
    }

    @Test func useMineSendsTheWholeChangeAgainstTheirRevision() async throws {
        let store = try await clash()
        defer { store.clear() }
        try store.retry(#require(store.pending.first?.id))
        try await store.sync { item in
            #expect(item.expectedRevision == 9)
            #expect(item.json["title"] as? String == "Mine")
            return try reply(task { $0.title = "Mine"; $0.revision = 10 })
        }
        #expect(store.pending.isEmpty)
    }

    @Test func keepTheirsStillSendsWhatDidNotClash() async throws {
        let store = try await clash()
        defer { store.clear() }
        try store.keepTheirs(#require(store.pending.first?.id))
        try await store.sync { item in
            #expect(item.expectedRevision == 9)
            #expect(item.json["title"] == nil)
            #expect(item.json["brief"] as? String == "Only mine")
            return try reply(task { $0.title = "Theirs"; $0.brief = "Only mine"; $0.revision = 10 })
        }
        #expect(store.pending.isEmpty)
    }

    @Test func ownEarlierEditIsNotAConflictWithTheNextOne() async throws {
        let open = try task()
        let store = try store([open])
        defer { store.clear() }
        try add(store, "PATCH", "/tasks/" + id, EditBody(title: "One", expectedRevision: open.revision))
        try add(store, "PATCH", "/tasks/" + id, EditBody(title: "Two", expectedRevision: open.revision))
        // Someone else added a brief in the meantime, so both have to be merged.
        var server = try task { $0.brief = "Theirs"; $0.revision = 7 }
        try await store.sync { item in
            guard item.expectedRevision == server.revision else { throw APIError.conflict("Revision changed", current: server) }
            server.title = try #require(item.json["title"] as? String)
            server.revision += 1
            return try reply(server)
        }
        #expect(store.pending.isEmpty)
        #expect(server.title == "Two")
        #expect(server.brief == "Theirs")
    }

    @Test func mergeRules() throws {
        let base = try task { $0.attachments = [Attachment(id: "a1", url: "https://x", title: "x", mimeType: "", addedAt: "")] }
        func merge<B: Encodable>(_ method: String, _ action: String, _ body: B, _ change: (inout TaskItem) -> Void) throws -> PendingChange.Merge {
            var current = base
            current.revision += 1
            change(&current)
            let item = PendingChange(method: method, path: "/tasks/\(id)" + action, body: try API.encoder.encode(body), base: base)
            return item.merge(onto: current)
        }
        // A note never clashes; what goes with it can.
        #expect(try merge("POST", "/checkpoint", CheckpointBody(note: "n")) { $0.title = "x"; $0.state = "done" } == .rebase)
        #expect(try merge("POST", "/checkpoint", CheckpointBody(note: "n", nextAction: "mine")) { $0.nextAction = "theirs" } == .conflict(["next_action"]))
        #expect(try merge("PATCH", "", EditBody(title: "same")) { $0.title = "same" } == .rebase)
        #expect(try merge("PATCH", "", EditBody(deadline: "2026-12-01")) { $0.deadline = .date("2026-12-01") } == .rebase)
        #expect(try merge("PATCH", "", EditBody(deadline: "in 3 weeks")) { $0.deadline = .date("2026-12-01") } == .conflict(["deadline"]))
        #expect(try merge("POST", "/complete", CompleteBody()) { $0.title = "x"; $0.nextActor = .user("sam") } == .rebase)
        #expect(try merge("POST", "/complete", CompleteBody(note: "n")) { $0.state = "done" } == .noteOnly)
        #expect(try merge("POST", "/complete", CompleteBody()) { $0.state = "shelved" } == .conflict(["state"]))
        #expect(try merge("POST", "/close", CloseBody(state: "shelved")) { $0.state = "done" } == .conflict(["state"]))
        #expect(try merge("POST", "/close", CloseBody(state: "shelved")) { $0.state = "shelved" } == .satisfied)
        #expect(try merge("POST", "/handoff", HandoffBody(to: "sam")) { $0.brief = "x" } == .rebase)
        #expect(try merge("POST", "/handoff", HandoffBody(to: "sam")) { $0.nextActor = .agent("claude") } == .conflict(["next_actor"]))
        #expect(try merge("DELETE", "/attachments/a1", RevisionBody()) { $0.attachments = [] } == .satisfied)
        #expect(try merge("DELETE", "/attachments/a1", RevisionBody()) { $0.title = "x" } == .rebase)
        // Without a common ancestor nothing says who changed what.
        let unknown = PendingChange(method: "PATCH", path: "/tasks/" + id, body: try API.encoder.encode(EditBody(title: "x")))
        #expect(unknown.merge(onto: base) == .conflict(["title"]))
    }

    @Test func aCaptureCanBeUsedBeforeItSyncs() async throws {
        let store = try store([])
        defer { store.clear() }
        try add(store, "POST", "/tasks", CaptureBody(title: "Buy sunscreen #home"))
        let now: NowView = try read(store, "/now")
        let captured = try #require(now.newItems.first?.task)
        #expect(captured.title == "Buy sunscreen")
        #expect(captured.area == "home")
        let listed: BrowseView = try read(store, "/browse", ["area": "home"])
        #expect(listed.items.map(\.id) == [captured.id])

        // Change it, give it a part, and finish it, all under its stand-in id.
        try add(store, "PATCH", "/tasks/" + captured.id, EditBody(title: "Buy SPF 50", expectedRevision: captured.revision))
        try add(store, "POST", "/tasks", CaptureBody(title: "Find the hat", parentId: captured.id))
        let detail: TaskView = try read(store, "/tasks/" + captured.id)
        #expect(detail.task.title == "Buy SPF 50")
        #expect(detail.parts?.map(\.title) == ["Find the hat"])

        var sent: [PendingChange] = []
        try await store.sync { item in
            sent.append(item)
            return try reply(task { $0.id = item.operation == .create ? "real\(sent.count)" : "real1"; $0.revision = sent.count == 2 ? 2 : 1 })
        }
        #expect(sent.map(\.path) == ["/tasks", "/tasks/real1", "/tasks"])
        #expect(sent[1].expectedRevision == 1)
        #expect(sent[2].json["parent_id"] as? String == "real1")
        // A screen still holding the stand-in id keeps working.
        try add(store, "POST", "/tasks/\(captured.id)/complete", CompleteBody(expectedRevision: captured.revision))
        #expect(store.pending.first?.path == "/tasks/real1/complete")
        #expect(store.pending.first?.expectedRevision == 1)
    }

    @Test func discardingACaptureDiscardsWhatDependsOnIt() throws {
        let store = try store([])
        defer { store.clear() }
        try add(store, "POST", "/tasks", CaptureBody(title: "Trip"))
        let trip = try #require(store.pending.first)
        try add(store, "POST", "/tasks", CaptureBody(title: "Part", parentId: trip.taskID))
        try add(store, "PATCH", "/tasks/" + trip.taskID, EditBody(title: "Big trip", expectedRevision: 0))
        try add(store, "POST", "/tasks", CaptureBody(title: "Unrelated"))
        try store.remove(trip.id)
        #expect(store.pending.map(\.label) == ["Unrelated"])
    }

    @Test func snoozePinAndPassingOnTakeEffectOnNow() throws {
        let one = try task { $0.id = "one" }
        let two = try task { $0.id = "two" }
        let three = try task { $0.id = "three" }
        let store = try store([one, two, three])
        defer { store.clear() }
        try add(store, "POST", "/tasks/one/snooze", SnoozeBody(until: "tomorrow"))
        try add(store, "POST", "/tasks/two/pin", PinBody(pinned: true))
        try add(store, "POST", "/tasks/three/handoff", HandoffBody(to: "agent:claude", expectedRevision: three.revision))
        let now: NowView = try read(store, "/now")
        #expect(now.plan.map(\.id) == ["two"])
        #expect(now.plan.first?.item.pinned == true)
        let snoozed: TaskView = try read(store, "/tasks/one")
        #expect(snoozed.status.snoozedUntil != nil)
        try add(store, "POST", "/tasks/one/snooze", SnoozeBody(until: nil))
        let again: NowView = try read(store, "/now")
        #expect(again.plan.map(\.id) == ["one", "two"])
    }

    @Test func outboxFromAnOlderBuildStillLoads() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let body = Data(#"{"title":"Old capture","idempotency_key":"k"}"#.utf8).base64EncodedString()
        try Data(#"{"server":"one","snapshots":{},"pending":[{"id":"p","method":"POST","path":"/tasks","body":"\#(body)","savedAt":0}]}"#.utf8).write(to: file)
        let store = OfflineStore(server: "one", file: file)
        defer { store.clear() }
        #expect(store.storageError == nil)
        #expect(store.pending.map(\.label) == ["Old capture"])
        #expect(store.cursor == nil)
    }

    @Test func aForgottenTaskLeavesTheRestSaved() throws {
        let store = try store([task(), task { $0.id = "other" }])
        defer { store.clear() }
        try store.setCursor("12")
        try store.forget(taskID: id)
        #expect(store.cached("/tasks/" + id) == nil)
        let list: TaskList = try read(store, "/tasks")
        #expect(list.tasks.map(\.id) == ["other"])
        let now: NowView = try read(store, "/now")
        #expect(now.plan.map(\.id) == ["other"])
        #expect(store.cursor == "12")
        #expect(try store.staleDetails(in: [task { $0.id = "other" }], changed: [], now: nil).isEmpty)
        #expect(try store.staleDetails(in: [task { $0.id = "other"; $0.revision += 1 }], changed: [], now: nil).count == 1)
        try store.invalidateSnapshots()
        #expect(store.cursor == nil)
    }

    @Test func pagesThatShowAChangedTaskAreRefreshedToo() throws {
        let parent = try task()
        let part = try task { $0.id = "part"; $0.parentId = id }
        let blocked = try task { $0.id = "blocked"; $0.waiting = Waiting(kind: "task", for: "", taskId: "part", since: "2026-09-30T00:00:00Z") }
        let other = try task { $0.id = "other" }
        let store = try store([parent, part, blocked, other])
        defer { store.clear() }
        var view = TaskView(task: parent, status: .unknown)
        view.parts = [part]
        try store.save(API.encoder.encode(view), path: "/tasks/" + id)
        func stale(_ tasks: [TaskItem], _ changed: Set<String>) -> Set<String> {
            Set(store.staleDetails(in: tasks, changed: changed, now: nil).map(\.id))
        }
        let all = [parent, part, blocked, other]
        #expect(stale(all, []) == [])
        #expect(stale(all, ["other"]) == ["other"])
        // The parent's title is on its part's page.
        #expect(stale(all, [id]) == [id, "part"])
        #expect(stale(all, ["part"]) == [id, "part", "blocked"])
        // It left one parent for another: both pages change.
        let moved = try task { $0.id = "part"; $0.parentId = "other"; $0.revision += 1 }
        #expect(stale([parent, moved, blocked, other], ["part"]) == [id, "part", "blocked", "other"])
    }

    @Test func anAnswerNeverLandsOnAnotherQuestion() async throws {
        func question(_ prompt: String) -> Question {
            Question(prompt: prompt, options: [], returnTo: .agent("claude"), askedAt: "2026-09-30T00:00:00Z", askedBy: Author(user: "alex", agent: "claude"))
        }
        let asked = try task { $0.question = question("Which plumber?") }
        let store = try store([asked])
        defer { store.clear() }
        try add(store, "POST", "/tasks/\(id)/answer", AnswerQuestionBody(answer: "Bob", expectedRevision: asked.revision))
        let replaced = try task { $0.question = question("Which electrician?"); $0.revision = 9 }
        try await store.sync { _ in throw APIError.conflict("Revision changed", current: replaced) }
        let refused = try #require(store.pending.first)
        #expect(refused.conflict?.fields == ["question"])
        try store.retry(refused.id)
        let sent = try #require(store.pending.first)
        #expect(sent.path == "/tasks/\(id)/checkpoint")
        #expect(sent.json["note"] as? String == "Answered “Which plumber?”: Bob")
        #expect(sent.json["answer"] == nil)
        #expect(sent.expectedRevision == 9)
    }

    @Test func waitingNeverSilentlyClearsANewQuestion() throws {
        let base = try task()
        let asked = try task {
            $0.revision = 9
            $0.question = Question(prompt: "Which plumber?", options: [], returnTo: .user("alex"), askedAt: "2026-09-30T00:00:00Z", askedBy: Author(user: "sam", agent: nil))
        }
        func change<B: Encodable>(_ body: B) throws -> PendingChange {
            PendingChange(method: "POST", path: "/tasks/\(id)/checkpoint", body: try API.encoder.encode(body), base: base)
        }
        #expect(try change(CheckpointBody(note: "n")).merge(onto: asked) == .rebase)
        var waiting = try change(CheckpointBody(note: "n", state: "waiting", waiting: WaitingBody(kind: "reply", for: "Bob")))
        #expect(waiting.merge(onto: asked) == .conflict(["question"]))
        let kept = waiting.yield(["question"], to: asked)
        #expect(kept)
        #expect(waiting.json["state"] == nil)
        #expect(waiting.json["waiting"] == nil)
        #expect(waiting.json["note"] as? String == "n")
    }

    @Test func keepingTheirsOnAHandoffKeepsTheNextAction() throws {
        let theirs = try task { $0.nextActor = .agent("claude"); $0.revision = 9 }
        for note in [nil, "n"] as [String?] {
            var change = PendingChange(
                method: "POST", path: "/tasks/\(id)/handoff",
                body: try API.encoder.encode(HandoffBody(to: "sam", note: note, nextAction: "Call Bob")), base: try task()
            )
            #expect(change.merge(onto: theirs) == .conflict(["next_actor"]))
            let kept = change.yield(["next_actor"], to: theirs)
            #expect(kept)
            #expect(change.operation == (note == nil ? .edit : .checkpoint))
            #expect(change.json["next_action"] as? String == "Call Bob")
            #expect(change.json["to"] == nil)
            #expect(change.json["note"] as? String == note)
            #expect(change.expectedRevision == 9)
        }
    }

    @Test func pinningATickedTaskLeavesItTicked() async throws {
        let done = try task { $0.state = "done" }
        let store = try store([done])
        defer { store.clear() }
        var saved = now([done])
        saved.plan[0].done = true
        try store.save(API.encoder.encode(saved), path: "/now")
        try add(store, "POST", "/tasks/\(id)/pin", PinBody(pinned: true))
        var shown: NowView = try read(store, "/now")
        #expect(shown.plan.first?.done == true)
        #expect(shown.plan.first?.item.pinned == true)
        // Still ticked once the pin has synced.
        try await store.sync { _ in
            var view = TaskView(task: done, status: .unknown)
            view.status.pinned = true
            return try API.encoder.encode(view)
        }
        #expect(store.pending.isEmpty)
        shown = try read(store, "/now")
        #expect(shown.plan.first?.done == true)
        try add(store, "POST", "/tasks/\(id)/reopen", RevisionBody(expectedRevision: done.revision))
        shown = try read(store, "/now")
        #expect(shown.plan.first?.done == false)
    }

    @Test func reopeningClashesWithWaitingButNotWithReopening() throws {
        let closed = try task { $0.state = "done" }
        let change = PendingChange(method: "POST", path: "/tasks/\(id)/reopen", body: try API.encoder.encode(RevisionBody()), base: closed)
        #expect(try change.merge(onto: task()) == .satisfied)
        #expect(try change.merge(onto: task { $0.state = "waiting" }) == .conflict(["state"]))
    }

    @Test func manyClashesEachGetTheirChoice() async throws {
        let tasks = try (1...8).map { n in try task { $0.id = "t\(n)" } }
        let store = try store(tasks)
        defer { store.clear() }
        for task in tasks { try add(store, "PATCH", "/tasks/" + task.id, EditBody(title: "Mine", expectedRevision: task.revision)) }
        try await store.sync { item in
            throw APIError.conflict("Revision changed", current: try task { $0.id = item.taskID; $0.title = "Theirs"; $0.revision = 9 })
        }
        #expect(store.pending.map { $0.conflict?.fields } == Array(repeating: ["title"], count: 8))
    }

    @Test func pinsAndSnoozesMadeElsewhereRefreshThePage() throws {
        let one = try task()
        let store = try store([one])
        defer { store.clear() }
        func stale(_ change: (inout QueueItem) -> Void) -> Bool {
            var now = now([one])
            change(&now.plan[0].item)
            return !store.staleDetails(in: [one], changed: [], now: now).isEmpty
        }
        #expect(!stale { _ in })
        #expect(stale { $0.pinned = true })
        #expect(stale { $0.snoozedUntil = "2999-01-01T00:00:00Z" })
        #expect(store.staleDetails(in: [one], changed: [], now: now([])).isEmpty)
        var status = TaskStatus.unknown
        status.pinned = true
        try store.save(API.encoder.encode(TaskView(task: one, status: status)), path: "/tasks/" + id)
        #expect(store.staleDetails(in: [one], changed: [], now: now([])).count == 1)
    }

    @Test func unsnoozingBringsATaskBackToNow() throws {
        let gone = try task()
        let later = try task { $0.id = "later"; $0.availableFrom = .date("2999-01-01") }
        let store = try store([gone, later])
        defer { store.clear() }
        try store.save(API.encoder.encode(now([])), path: "/now")
        var status = TaskStatus.unknown
        status.snoozedUntil = "2999-01-01T00:00:00Z"
        for task in [gone, later] { try store.save(API.encoder.encode(TaskView(task: task, status: status)), path: "/tasks/" + task.id) }
        try add(store, "PATCH", "/tasks/" + id, EditBody(brief: "x", expectedRevision: gone.revision))
        var shown: NowView = try read(store, "/now")
        #expect(shown.items.isEmpty)
        for task in [gone, later] { try add(store, "POST", "/tasks/\(task.id)/snooze", SnoozeBody(until: nil)) }
        shown = try read(store, "/now")
        #expect(shown.items.map(\.id) == [id])
    }

    @Test func weekdaysReadTheWayTheServerReadsThem() throws {
        let saved = Household.zone
        defer { Household.zone = saved }
        Household.zone = try #require(TimeZone(identifier: "Australia/Sydney"))
        let monday = try #require(ISO8601DateFormatter().date(from: "2026-10-04T22:00:00Z"))
        #expect(PendingChange.moment("tomorrow", from: monday) == .date("2026-10-06"))
        #expect(PendingChange.moment("sat", from: monday) == .date("2026-10-10"))
        #expect(PendingChange.moment("mon", from: monday) == .date("2026-10-05"))
        #expect(PendingChange.moment("next mon", from: monday) == .date("2026-10-12"))
        #expect(PendingChange.moment("next sat", from: monday) == .date("2026-10-10"))
        #expect(PendingChange.moment("in 3 weeks", from: monday) == nil)
    }
}
