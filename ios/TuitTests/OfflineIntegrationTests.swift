import Foundation
import Testing
@testable import Tuit

/// Run with `npm run test:ios:offline`: real PostgreSQL and REST, with a fault-injecting proxy.
@Suite(.serialized) @MainActor
struct OfflineIntegrationTests {
    struct Config: Decodable { var base: String; var token: String; var taskID: String }
    private static let fixtureRequired =
        ProcessInfo.processInfo.environment["TUIT_OFFLINE_FIXTURE_REQUIRED"] == "1"

    private func config() async throws -> Config? {
        let url = URL(string: "http://localhost:18089/config")!
        let (data, response): (Data, URLResponse)
        if Self.fixtureRequired {
            (data, response) = try await URLSession.shared.data(from: url)
        } else {
            // Ordinary Xcode runs need no server; the dedicated runner makes these tests required.
            guard let result = try? await URLSession.shared.data(from: url) else { return nil }
            (data, response) = result
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Config.self, from: data)
    }
    private func mode(_ value: String) async throws {
        let (_, response) = try await URLSession.shared.data(from: URL(string: "http://localhost:18089/mode/" + value)!)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
    }

    @Test func lostCaptureResponseRelaunchAndReconnectCreateExactlyOneTask() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json")
        let store = OfflineStore(server: config.base, file: file)
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let title = "Capture after lost response \(UUID())"
        try await mode("lose-write")
        do {
            let _: TaskView = try await api.post("/tasks", CaptureBody(title: title))
            Issue.record("Lost response must be pending")
        } catch APIError.queued { }
        #expect(store.pending.count == 1)
        let relaunched = OfflineStore(server: config.base, file: file)
        let restored = API(base: api.base, credentials: .debug(config.token), offlineStore: relaunched)
        try await mode("online")
        try await restored.sync()
        #expect(relaunched.pending.isEmpty)
        let list: TaskList = try await restored.get("/tasks")
        #expect(list.tasks.filter { $0.title == title }.count == 1)
        relaunched.clear()
    }

    @Test func savedReadsAndCompletionRecoverWithoutLosingHistory() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear() }
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let created: TaskView = try await api.post("/tasks", CaptureBody(title: "Offline completion \(UUID())"))
        let saved: TaskView = try await api.get("/tasks/\(created.task.id)")
        try await mode("offline")
        let cached: TaskView = try await api.get("/tasks/\(created.task.id)")
        #expect(cached.activity?.count == saved.activity?.count)
        do {
            let _: TaskView = try await api.post("/tasks/\(created.task.id)/complete", CompleteBody(expectedRevision: saved.task.revision))
        } catch APIError.queued { }
        #expect(store.pending.count == 1)
        try await mode("online")
        try await api.sync()
        let done: TaskView = try await api.get("/tasks/\(created.task.id)")
        #expect(done.task.state == "done")
        #expect(done.task.revision == saved.task.revision + 1)
        #expect((done.activity?.count ?? 0) > (saved.activity?.count ?? 0))
    }

    @Test func expiredAccessTokenStillAllowsSavedReadsWithoutSigningOutOffline() async throws {
        guard let config = try await config() else { return }
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear(); Credentials.clear() }
        let provider = IdentityProvider(authorizationEndpoint: URL(string: config.base + "/authorize")!, tokenEndpoint: URL(string: config.base + "/token")!)
        let credentials = try #require(Credentials.signedIn(provider, TokenGrant(accessToken: "expired-fixture", refreshToken: "fixture-refresh", expiresIn: -1)))
        try store.save(Data(taskJSON.utf8), path: "/tasks/saved")
        try await mode("offline")
        let api = API(base: URL(string: config.base)!, credentials: credentials, offlineStore: store)
        let cached: TaskView = try await api.get("/tasks/saved")
        #expect(cached.task.id == "mygvj5ep")
        #expect(store.offline)
        #expect(Credentials.stored()?.offlineIdentity == credentials.offlineIdentity)
        try await mode("online")
    }

    @Test func multipleOfflineEditsToTheSameSavedRevisionSyncInOrder() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear() }
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let created: TaskView = try await api.post("/tasks", CaptureBody(title: "Ordered offline edits"))
        try await mode("offline")
        do {
            let _: TaskView = try await api.post("/tasks/\(created.task.id)/checkpoint", CheckpointBody(note: "Offline note", nextAction: "Call the vet", expectedRevision: created.task.revision))
        } catch APIError.queued { }
        let edit = EditBody(title: "Edited on the flight", expectedRevision: created.task.revision)
        do {
            let _: TaskView = try await api.patch("/tasks/\(created.task.id)", edit)
        } catch APIError.queued { }
        #expect(store.pending.count == 2)
        try await mode("online")
        try await api.sync()
        #expect(store.pending.isEmpty)
        let current: TaskView = try await api.get("/tasks/\(created.task.id)")
        #expect(current.task.title == "Edited on the flight")
        #expect(current.task.nextAction == "Call the vet")
        #expect(current.task.revision == created.task.revision + 2)
        #expect(current.activity?.contains { $0.body == "Offline note" } == true)
    }

    @Test func concurrentServerEditBlocksOfflineEditWithoutOverwriting() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear() }
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let remote = API(base: api.base, credentials: .debug(config.token))
        let created: TaskView = try await api.post("/tasks", CaptureBody(title: "Conflict fixture"))
        try await mode("offline")
        do {
            let _: TaskView = try await api.patch("/tasks/\(created.task.id)", EditBody(title: "Offline edit", expectedRevision: created.task.revision))
        } catch APIError.queued { }
        try await mode("online")
        let _: TaskView = try await remote.patch("/tasks/\(created.task.id)", EditBody(title: "Someone else's edit", expectedRevision: created.task.revision))
        try await api.sync()
        #expect(store.pending.first?.conflict?.fields == ["title"])
        let current: TaskView = try await remote.get("/tasks/\(created.task.id)")
        #expect(current.task.title == "Someone else's edit")
    }

    @Test func doneTwiceAndLaterChangesAllSync() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear() }
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let created: TaskView = try await api.post("/tasks", CaptureBody(title: "Done twice \(UUID())"))
        let path = "/tasks/\(created.task.id)"
        let _: TaskView = try await api.get(path)
        // The widget (no outbox) and then the app, still showing it open, both finish it.
        let widget = API(base: api.base, credentials: .debug(config.token))
        let _: TaskView = try await widget.post(path + "/complete", CompleteBody(expectedRevision: created.task.revision))
        try await mode("offline")
        for note in [nil, "Vet says Friday"] as [String?] {
            do {
                let _: TaskView = try await api.post(path + "/complete", CompleteBody(note: note, expectedRevision: created.task.revision))
            } catch APIError.queued { }
        }
        let later = "Captured after \(UUID())"
        do { let _: TaskView = try await api.post("/tasks", CaptureBody(title: later)) } catch APIError.queued { }
        try await mode("online")
        try await api.sync()
        #expect(store.pending.isEmpty)
        let done: TaskView = try await widget.get(path)
        #expect(done.task.state == "done")
        #expect(done.activity?.filter { $0.kind == "completion" }.count == 1)
        #expect(done.activity?.contains { $0.body == "Vet says Friday" } == true)
        let list: TaskList = try await widget.get("/tasks")
        #expect(list.tasks.contains { $0.title == later })
    }

    @Test func offlineWorkOnACaptureAndASnoozeReachTheServer() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear() }
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let remote = API(base: api.base, credentials: .debug(config.token))
        let known: TaskView = try await api.post("/tasks", CaptureBody(title: "Snoozed offline \(UUID())"))
        try await mode("offline")
        let title = "Packed offline \(UUID())"
        do { let _: TaskView = try await api.post("/tasks", CaptureBody(title: "Pack")) } catch APIError.queued { }
        let local = try #require(store.pending.first?.taskID)
        let page: TaskView = try await api.get("/tasks/" + local)
        do { let _: TaskView = try await api.patch("/tasks/" + local, EditBody(title: title, expectedRevision: page.task.revision)) } catch APIError.queued { }
        do { let _: TaskView = try await api.post("/tasks/\(local)/complete", CompleteBody(expectedRevision: page.task.revision)) } catch APIError.queued { }
        do { let _: TaskView = try await api.post("/tasks/\(known.task.id)/snooze", SnoozeBody(until: "tomorrow")) } catch APIError.queued { }
        try await mode("online")
        try await api.sync()
        #expect(store.pending.isEmpty)
        let list: TaskList = try await remote.get("/tasks")
        #expect(list.tasks.filter { $0.title == title }.map(\.state) == ["done"])
        let snoozed: TaskView = try await remote.get("/tasks/\(known.task.id)")
        #expect(snoozed.status.snoozedUntil != nil)
        // The page opened under the stand-in id is now the real task.
        let same: TaskView = try await api.get("/tasks/" + local)
        #expect(same.task.title == title)
    }

    @Test func editsToDifferentFieldsMergeAndTheSameFieldAsks() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let store = OfflineStore(server: config.base, file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        defer { store.clear() }
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token), offlineStore: store)
        let remote = API(base: api.base, credentials: .debug(config.token))
        let created: TaskView = try await api.post("/tasks", CaptureBody(title: "Merge fixture"))
        let path = "/tasks/\(created.task.id)"
        try await mode("offline")
        do { let _: TaskView = try await api.patch(path, EditBody(brief: "Mine", expectedRevision: created.task.revision)) } catch APIError.queued { }
        do { let _: TaskView = try await api.patch(path, EditBody(title: "My title", expectedRevision: created.task.revision)) } catch APIError.queued { }
        try await mode("online")
        let _: TaskView = try await remote.patch(path, EditBody(title: "Their title", nextAction: "Theirs", expectedRevision: created.task.revision))
        try await api.sync()
        let merged: TaskView = try await remote.get(path)
        #expect(merged.task.brief == "Mine")
        #expect(merged.task.nextAction == "Theirs")
        #expect(merged.task.title == "Their title")
        #expect(store.pending.map { $0.conflict?.fields } == [["title"]])
        try store.retry(#require(store.pending.first?.id))
        try await api.sync()
        #expect(store.pending.isEmpty)
        let chosen: TaskView = try await remote.get(path)
        #expect(chosen.task.title == "My title")
    }

    @Test func browseEndpointAndNarrowedNowWorkAgainstRealServer() async throws {
        guard let config = try await config() else { return }
        try await mode("online")
        let api = API(base: URL(string: config.base)!, credentials: .debug(config.token))
        let area = "browseint\(UUID().uuidString.prefix(6).lowercased())"

        let mine: TaskView = try await api.post("/tasks", CaptureBody(title: "My \(area) task #\(area)"))
        let agent: TaskView = try await api.post("/tasks", CaptureBody(title: "Agent \(area) task #\(area)"))
        let _: TaskView = try await api.post("/tasks/\(agent.task.id)/handoff", HandoffBody(to: "agent:claude", note: "Hand off to agent", expectedRevision: agent.task.revision))
        let done: TaskView = try await api.post("/tasks", CaptureBody(title: "Done \(area) task #\(area)"))
        let _: TaskView = try await api.post("/tasks/\(done.task.id)/complete", CompleteBody(expectedRevision: done.task.revision))

        struct AreaHideBody: Encodable { var hiddenByDefault: Bool }
        struct AreaReply: Decodable {}
        let _: AreaReply = try await api.patch("/areas/\(area)", AreaHideBody(hiddenByDefault: true))

        let narrowedNow: NowView = try await api.get("/now", query: ["area": area])
        #expect(narrowedNow.area == area)
        #expect(narrowedNow.areaHidden == true)
        #expect(narrowedNow.otherCountInArea == 1)

        let activeInArea: BrowseView = try await api.get("/browse", query: ["area": area])
        #expect(activeInArea.state == "active")
        #expect(activeInArea.areas.contains(area))
        #expect(activeInArea.items.map(\.id).sorted() == [mine.task.id, agent.task.id].sorted())
        #expect(activeInArea.items.allSatisfy { $0.status != nil })

        let closedInArea: BrowseView = try await api.get("/browse", query: ["area": area, "state": "closed"])
        #expect(closedInArea.items.map(\.id) == [done.task.id])
        #expect(closedInArea.items.first?.status == nil)

        let searchAll: BrowseView = try await api.get("/browse", query: ["area": area, "q": "Done \(area)"])
        #expect(searchAll.state == "all")
        #expect(searchAll.items.map(\.id) == [done.task.id])

        // Clean up active tasks so subsequent UI tests start with a compact list.
        let _: TaskView = try await api.post("/tasks/\(mine.task.id)/complete", CompleteBody(expectedRevision: mine.task.revision))
        let agentLatest: TaskView = try await api.get("/tasks/\(agent.task.id)")
        let _: TaskView = try await api.post("/tasks/\(agent.task.id)/complete", CompleteBody(expectedRevision: agentLatest.task.revision))
    }
}
