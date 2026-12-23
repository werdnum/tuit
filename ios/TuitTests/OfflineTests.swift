import Foundation
import Testing
@testable import Tuit

@Suite(.serialized) @MainActor
struct OfflineTests {
    private func store() -> OfflineStore {
        OfflineStore(server: "https://one.example", file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
    }
    private var response: Data { Data(taskJSON.utf8) }
    private func body(_ title: String = "Capture") throws -> Data {
        try API.encoder.encode(CaptureBody(title: title))
    }

    @Test func snapshotsAndOutboxSurviveRelaunch() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json")
        let first = OfflineStore(server: "one", file: file)
        try first.save(response, path: "/tasks/id")
        let pending = try first.enqueue(method: "POST", path: "/tasks", body: body())
        let second = OfflineStore(server: "one", file: file)
        #expect(second.cached("/tasks/id") == response)
        #expect(second.pending.first?.id == pending.id)
        #expect(second.pending.first?.body == pending.body)
        second.clear()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func serverSwitchAndSignOutCannotReuseData() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json")
        let first = OfflineStore(server: "one", file: file)
        try first.save(response, path: "/me")
        _ = try first.enqueue(method: "POST", path: "/tasks", body: body())
        let second = OfflineStore(server: "two", file: file)
        #expect(second.cached("/me") == nil)
        #expect(second.pending.isEmpty)
        second.clear()
        await #expect(throws: CancellationError.self) { try second.save(response, path: "/me") }
        #expect(second.cached("/me") == nil)
    }

    @Test func corruptOutboxIsPreservedAndCannotBeOverwritten() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let original = Data("corrupt but potentially recoverable".utf8)
        try original.write(to: file)
        let store = OfflineStore(server: "one", file: file)
        defer { store.clear() }
        #expect(store.storageError != nil)
        #expect(throws: (any Error).self) { try store.enqueue(method: "POST", path: "/tasks", body: body()) }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func refreshedTaskListRemovesNoLongerVisibleDetails() throws {
        let store = store()
        defer { store.clear() }
        try store.save(response, path: "/tasks/mygvj5ep")
        try store.save(try API.encoder.encode(TaskList(tasks: [])), path: "/tasks")
        #expect(store.cached("/tasks/mygvj5ep") == nil)
    }

    @Test func completionRecordsTapTimeBeforeReconnect() throws {
        let body = CompleteBody(expectedRevision: 3)
        #expect(body.at != nil)
        let at = try #require(body.at.flatMap { ISO8601DateFormatter().date(from: $0) })
        #expect(abs(at.timeIntervalSinceNow) < 2)
    }

    @Test func credentialIdentitySurvivesColdLaunchAndChangesOnNewSignIn() throws {
        defer { Credentials.clear() }
        let first = Credentials.pasted("offline-tests-personal-token")
        let restored = try #require(Credentials.stored())
        #expect(restored.offlineIdentity == first.offlineIdentity)
        let second = Credentials.pasted("another-offline-tests-token")
        #expect(second.offlineIdentity != first.offlineIdentity)
    }

    @Test func chainedRevisionKeepsIdempotencyKeyAndLeavesDifferentRevisionsAlone() async throws {
        let store = store()
        defer { store.clear() }
        _ = try store.enqueue(method: "PATCH", path: "/tasks/mygvj5ep", body: API.encoder.encode(EditBody(title: "first", expectedRevision: 1)))
        let chained = EditBody(title: "second", expectedRevision: 1)
        _ = try store.enqueue(method: "PATCH", path: "/tasks/mygvj5ep", body: API.encoder.encode(chained))
        _ = try store.enqueue(method: "PATCH", path: "/tasks/mygvj5ep", body: API.encoder.encode(EditBody(title: "different", expectedRevision: 99)))
        var sent = 0
        try await store.sync { _ in
            sent += 1
            if sent > 1 { throw APIError.transport("Stop after first acknowledgement") }
            return response
        }
        let second = try JSONSerialization.jsonObject(with: #require(store.pending.first?.body)) as! [String: Any]
        #expect(second["expected_revision"] as? Int == 2)
        #expect(second["idempotency_key"] as? String == chained.idempotencyKey)
        let other = try JSONSerialization.jsonObject(with: #require(store.pending.last?.body)) as! [String: Any]
        #expect(other["expected_revision"] as? Int == 99)
    }

    @Test func exactSavedSearchResultsStillRespectTheSelectedState() throws {
        let store = store()
        defer { store.clear() }
        let waiting = try API.decoder.decode(TaskView.self, from: response).task
        var done = waiting
        done.id = "done-task"
        done.state = "done"
        let query = ["state": "done", "q": "vet"]
        // REST search includes every matching closed state regardless of this state parameter.
        try store.save(API.encoder.encode(TaskList(tasks: [waiting, done])), path: "/tasks", query: query)
        let cached = try API.decoder.decode(TaskList.self, from: #require(store.cached("/tasks", query: query)))
        #expect(cached.inState("done").map(\.id) == [done.id])
        #expect(cached.inState("waiting").map(\.id) == [waiting.id])
        #expect(cached.inState("active").map(\.id) == [waiting.id])
    }

    @Test func mutationAcknowledgementRetainsDownloadedHistory() async throws {
        let store = store()
        defer { store.clear() }
        let previous = try API.decoder.decode(TaskView.self, from: response)
        try store.save(response, path: "/tasks/" + previous.task.id)
        _ = try store.enqueue(method: "POST", path: "/tasks/\(previous.task.id)/complete", body: API.encoder.encode(CompleteBody(expectedRevision: previous.task.revision)))
        var mutation = previous
        mutation.task.state = "done"
        mutation.task.revision += 1
        mutation.activity = nil
        try await store.sync { _ in try API.encoder.encode(mutation) }
        let saved = try API.decoder.decode(TaskView.self, from: #require(store.cached("/tasks/" + previous.task.id)))
        #expect(saved.task.state == "done")
        #expect(saved.task.revision == previous.task.revision + 1)
        #expect(saved.activity == previous.activity)
    }

    @Test func mutationAcknowledgementRetainsPartsAndParentRefUnlessChanged() async throws {
        let store = store()
        defer { store.clear() }
        var previous = try API.decoder.decode(TaskView.self, from: response)
        var child = previous.task
        child.id = "part-1"
        child.title = "book the Eurostar"
        child.parentId = previous.task.id
        previous.parts = [child]
        previous.task.parentId = "parent-1"
        previous.partOf = TaskRef(id: "parent-1", title: "Europe trip", state: "open")
        try store.save(try API.encoder.encode(previous), path: "/tasks/" + previous.task.id)

        // Ordinary edit keeps both parts and partOf.
        _ = try store.enqueue(method: "PATCH", path: "/tasks/\(previous.task.id)", body: API.encoder.encode(EditBody(title: "Renamed", expectedRevision: previous.task.revision)))
        var editResp = previous
        editResp.task.title = "Renamed"
        editResp.task.revision += 1
        editResp.parts = nil
        editResp.partOf = nil
        editResp.activity = nil
        try await store.sync { _ in try API.encoder.encode(editResp) }
        let afterEdit = try API.decoder.decode(TaskView.self, from: #require(store.cached("/tasks/" + previous.task.id)))
        #expect(afterEdit.parts?.map(\.id) == ["part-1"])
        #expect(afterEdit.partOf == previous.partOf)

        // Closing with open_parts does not retain stale parts; detaching parent does not retain partOf.
        _ = try store.enqueue(method: "POST", path: "/tasks/\(previous.task.id)/complete", body: API.encoder.encode(CompleteBody(expectedRevision: editResp.task.revision, openParts: "done")))
        var closeResp = editResp
        closeResp.task.state = "done"
        closeResp.task.parentId = nil
        closeResp.task.revision += 1
        try await store.sync { _ in try API.encoder.encode(closeResp) }
        let afterClose = try API.decoder.decode(TaskView.self, from: #require(store.cached("/tasks/" + previous.task.id)))
        #expect(afterClose.parts == nil)
        #expect(afterClose.partOf == nil)
    }

    @Test func queriesAreIsolatedAndCanonical() throws {
        let store = store()
        defer { store.clear() }
        try store.save(response, path: "/now", query: ["area": "home", "other": "x"])
        #expect(store.cached("/now", query: ["other": "x", "area": "home"]) == response)
        #expect(store.cached("/now", query: ["area": "work", "other": "x"]) == nil)
        #expect(OfflineStore.key("/tasks", ["a": "b&c=d"]) != OfflineStore.key("/tasks", ["a": "b", "c": "d"]))
    }

    @Test func offlineSearchAndFiltersUseSavedTasksAndNotes() throws {
        let store = store()
        defer { store.clear() }
        let view = try API.decoder.decode(TaskView.self, from: response)
        try store.save(try API.encoder.encode(TaskList(tasks: [view.task])), path: "/tasks")
        try store.save(response, path: "/tasks/\(view.task.id)")
        let matches = try API.decoder.decode(TaskList.self, from: #require(store.cached("/tasks", query: ["state": "waiting", "q": "NO ANSWER"])))
        #expect(matches.tasks.map(\.id) == [view.task.id])
        let wrongState = try API.decoder.decode(TaskList.self, from: #require(store.cached("/tasks", query: ["state": "done"])))
        #expect(wrongState.tasks.isEmpty)
        let byArea = try API.decoder.decode(TaskList.self, from: #require(store.cached("/tasks", query: ["area": "#Home", "state": "active"])))
        #expect(byArea.tasks.map(\.id) == [view.task.id])
        let wrongArea = try API.decoder.decode(TaskList.self, from: #require(store.cached("/tasks", query: ["area": "none"])))
        #expect(wrongArea.tasks.isEmpty)
    }

    @Test func offlineBrowseSynthesizesAreasStatesPagingAndStatus() throws {
        let store = store()
        defer { store.clear() }
        let waitingView = try API.decoder.decode(TaskView.self, from: response)
        var secOpen = waitingView.task
        secOpen.id = "sec-open"
        secOpen.title = "Bump openssl"
        secOpen.state = "open"
        secOpen.area = "security"
        secOpen.waiting = nil
        var secClosed = secOpen
        secClosed.id = "sec-closed"
        secClosed.title = "Patch curl"
        secClosed.state = "done"
        secClosed.closedAt = "2026-09-30T02:00:00Z"
        var untagged = secOpen
        untagged.id = "untagged"
        untagged.title = "Untagged errand"
        untagged.area = nil

        try store.save(try API.encoder.encode(TaskList(tasks: [waitingView.task, secOpen, secClosed, untagged])), path: "/tasks")
        try store.save(response, path: "/tasks/\(waitingView.task.id)")

        let active = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse")))
        #expect(active.state == "active")
        #expect(active.total == 3)
        #expect(active.moreCount == 0)
        #expect(active.areas == ["home", "security"])
        #expect(active.hasNoArea == true)
        #expect(active.items.first { $0.id == waitingView.task.id }?.status?.urgent == "deadline tomorrow")

        let paged = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["limit": "2"])))
        #expect(paged.items.count == 2)
        #expect(paged.total == 3)
        #expect(paged.moreCount == 1)

        let closedSec = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["area": "#Security", "state": "closed"])))
        #expect(closedSec.items.map(\.id) == ["sec-closed"])
        #expect(closedSec.items.first?.status == nil)

        let noArea = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["area": "none", "state": "active"])))
        #expect(noArea.items.map(\.id) == ["untagged"])

        let searchDefault = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["q": "curl"])))
        #expect(searchDefault.state == "all")
        #expect(searchDefault.items.map(\.id) == ["sec-closed"])

        let searchByNote = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["q": "NO ANSWER", "state": "waiting"])))
        #expect(searchByNote.items.map(\.id) == [waitingView.task.id])

        // Exclude one area ("all except home") and respect cached hidden_by_default areas offline.
        let exceptHome = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["exclude_area": "home"])))
        #expect(exceptHome.items.map(\.id).sorted() == ["sec-open", "untagged"])
        #expect(exceptHome.isDefaultAreas == false)

        let settings = AreaSettingsList(areas: [
            AreaSetting(area: "security", hiddenByDefault: true, defaultHiddenByDefault: true, userHiddenByDefault: nil)
        ])
        try store.save(try API.encoder.encode(settings), path: "/areas", query: ["all": "1"])
        let defaultWithHidden = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse")))
        #expect(defaultWithHidden.hiddenByDefault == ["security"])
        #expect(defaultWithHidden.items.map(\.id).sorted() == [waitingView.task.id, "untagged"].sorted())

        let includeHidden = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["include_area": "security"])))
        #expect(includeHidden.items.map(\.id).sorted() == [waitingView.task.id, "sec-open", "untagged"].sorted())

        // Recording an acknowledged area-setting change updates cached settings and drops stale browse snapshots.
        try store.save(try API.encoder.encode(defaultWithHidden), path: "/browse")
        try store.recordAreaSetting(AreaSetting(area: "security", hiddenByDefault: false, defaultHiddenByDefault: true, userHiddenByDefault: false))
        let afterUnhide = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse")))
        #expect(afterUnhide.hiddenByDefault == [])
        #expect(afterUnhide.items.map(\.id).sorted() == [waitingView.task.id, "sec-open", "untagged"].sorted())

        // A newer /now snapshot overrides an older /areas snapshot when synthesizing offline browse.
        let newerNow = NowView(
            date: "2026-09-30", area: nil, areas: ["home", "security"],
            hiddenByDefault: ["home"],
            plan: [], newItems: [], also: [], moreCount: 0, urgent: [],
            enoughUntil: nil, waitingCount: 0, restingCount: 0, away: nil
        )
        try store.save(try API.encoder.encode(newerNow), path: "/now")
        let fromNewerNow = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse")))
        #expect(fromNewerNow.hiddenByDefault == ["home"])
        #expect(fromNewerNow.items.map(\.id).sorted() == ["sec-open", "untagged"].sorted())
    }

    @Test func refreshedTaskListDropsStaleBrowseSnapshots() throws {
        let store = store()
        defer { store.clear() }
        let view = try API.decoder.decode(TaskView.self, from: response)
        let browse = BrowseView(
            state: "active", area: "home", q: "",
            items: [BrowseItem(task: view.task, status: view.status)],
            total: 1, moreCount: 0, areas: ["home"], hasNoArea: false
        )
        try store.save(try API.encoder.encode(browse), path: "/browse", query: ["area": "home"])
        try store.save(try API.encoder.encode(TaskList(tasks: [])), path: "/tasks")
        let fresh = try API.decoder.decode(BrowseView.self, from: #require(store.cached("/browse", query: ["area": "home"])))
        #expect(fresh.items.isEmpty)
        #expect(fresh.total == 0)
    }

    @Test func lostResponseKeepsExactBodyAndReplaysOnce() async throws {
        let store = store()
        defer { store.clear() }
        let item = try store.enqueue(method: "POST", path: "/tasks", body: body())
        await storeSyncTransport(store)
        #expect(store.offline)
        #expect(store.pending.first?.body == item.body)
        var sent: [Data] = []
        try await store.sync { request in sent.append(request.body); return response }
        try await store.sync { _ in Issue.record("Already acknowledged"); return response }
        #expect(sent == [item.body])
        #expect(store.pending.isEmpty)
        #expect(!store.offline)
        #expect(store.cached("/tasks/mygvj5ep") == response)
    }

    private func storeSyncTransport(_ store: OfflineStore) async {
        try? await store.sync { _ in throw APIError.transport("Lost response") }
    }

    @Test func concurrentSyncDoesNotDuplicateDelivery() async throws {
        let store = store()
        defer { store.clear() }
        _ = try store.enqueue(method: "POST", path: "/tasks", body: body())
        var sent = 0
        try await store.sync { _ in
            sent += 1
            try await store.sync { _ in Issue.record("Reentrant sync sent twice"); return response }
            return response
        }
        #expect(sent == 1)
    }

    @Test func refusedChangeHoldsBackOnlyItsOwnTask() async throws {
        let store = store()
        defer { store.clear() }
        let first = try store.enqueue(method: "PATCH", path: "/tasks/id", body: body("first"))
        let second = try store.enqueue(method: "PATCH", path: "/tasks/id", body: body("second"))
        let other = try store.enqueue(method: "POST", path: "/tasks", body: body("other"))
        var sent: [String] = []
        try await store.sync { item in
            sent.append(item.id)
            if item.id == first.id { throw APIError.conflict("Revision changed") }
            return response
        }
        #expect(sent == [first.id, other.id])
        #expect(store.pending.map(\.id) == [first.id, second.id])
        #expect(store.pending.first?.problem?.contains("Revision changed") == true)
        try await store.sync { _ in Issue.record("Conflict was retried automatically"); return response }
        try store.remove(first.id)
        try await store.sync { _ in return response }
        #expect(store.pending.isEmpty)
    }

    @Test func invalidResponseIsNotAcknowledged() async throws {
        let store = store()
        defer { store.clear() }
        _ = try store.enqueue(method: "POST", path: "/tasks", body: body())
        try await store.sync { _ in Data("garbled".utf8) }
        #expect(store.pending.count == 1)
        #expect(store.pending.first?.problem != nil)
    }

    @Test func revokedCredentialsDoNotReplayOrDiscardPending() async throws {
        let store = store()
        defer { store.clear() }
        _ = try store.enqueue(method: "POST", path: "/tasks", body: body())
        do {
            try await store.sync { _ in throw APIError.unauthenticated }
            Issue.record("Must propagate authentication failure")
        } catch APIError.unauthenticated { }
        #expect(store.pending.count == 1)
        #expect(store.pending.first?.problem == nil)
    }

    @Test func signOutDuringDeliveryCannotRestoreSnapshots() async throws {
        let store = store()
        _ = try store.enqueue(method: "POST", path: "/tasks", body: body())
        try await store.sync { _ in store.clear(); return response }
        #expect(store.pending.isEmpty)
        #expect(store.cached("/tasks/mygvj5ep") == nil)
    }

    @Test func diskFailureCannotReportSaved() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = OfflineStore(server: "one", file: file.appending(path: "offline.json"))
        #expect(throws: (any Error).self) { try store.enqueue(method: "POST", path: "/tasks", body: body()) }
        #expect(store.pending.isEmpty)
        #expect(store.storageError != nil)
    }

    @Test func revisionAndKeyArePreservedForQueuedEdits() throws {
        let body = EditBody(title: "offline edit", expectedRevision: 42)
        let data = try API.encoder.encode(body)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        #expect(json["expected_revision"] as? Int == 42)
        #expect(json["idempotency_key"] as? String == body.idempotencyKey)
        #expect(API.canQueue("PATCH", "/tasks/id", data))
        #expect(!API.canQueue("POST", "/now/enough", data))
        #expect(API.canQueue("POST", "/tasks/id/snooze", try API.encoder.encode(SnoozeBody(until: "tomorrow"))))
        #expect(API.canQueue("POST", "/tasks/id/pin", try API.encoder.encode(PinBody(pinned: true))))
    }
}

nonisolated private final class OfflineProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var reply: (@Sendable (URLRequest) throws -> (Int, Data))?
    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    nonisolated override func startLoading() {
        do {
            let (status, data) = try Self.reply!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    nonisolated override func stopLoading() { }
}

@Suite(.serialized) @MainActor
struct OfflineAPITests {
    private func setup() -> (API, OfflineStore) {
        let store = OfflineStore(server: "https://offline.example", file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineProtocol.self]
        return (API(base: URL(string: "https://offline.example")!, credentials: .debug("test"), offlineStore: store, urlSession: URLSession(configuration: config)), store)
    }

    @Test func onlineReadThenOfflineUsesSavedData() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        let data = Data(taskJSON.utf8)
        OfflineProtocol.reply = { _ in (200, data) }
        let online: TaskView = try await api.get("/tasks/id")
        OfflineProtocol.reply = { _ in throw URLError(.notConnectedToInternet) }
        let offline: TaskView = try await api.get("/tasks/id")
        #expect(offline.task.id == online.task.id)
        #expect(store.offline)
    }

    @Test func serverRejectionCannotFallBackToPrivateSnapshot() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        try store.save(Data(taskJSON.utf8), path: "/tasks/id")
        OfflineProtocol.reply = { _ in (403, Data(#"{"error":"forbidden","message":"Private"}"#.utf8)) }
        do {
            let _: TaskView = try await api.get("/tasks/id")
            Issue.record("Returned cached unauthorized task")
        } catch APIError.server { }
        #expect(!store.offline)
        #expect(store.cached("/tasks/id") == nil)
    }

    @Test func captureIsDurableAndReconnectReplaysSameKey() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        let capture = CaptureBody(title: "offline capture")
        OfflineProtocol.reply = { _ in throw URLError(.networkConnectionLost) }
        do {
            let _: TaskView = try await api.post("/tasks", capture)
            Issue.record("Reported remote success offline")
        } catch APIError.queued { }
        #expect(store.pending.count == 1)
        let saved = try JSONSerialization.jsonObject(with: #require(store.pending.first?.body)) as! [String: Any]
        #expect(saved["idempotency_key"] as? String == capture.idempotencyKey)
        let data = Data(taskJSON.utf8)
        OfflineProtocol.reply = { request in
            #expect(request.httpMethod == "POST")
            return (201, data)
        }
        try await api.sync()
        #expect(store.pending.isEmpty)
    }

    @Test func onlineCaptureReturnsAuthoritativeResponse() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        let data = Data(taskJSON.utf8)
        OfflineProtocol.reply = { _ in (201, data) }
        let captured: TaskView = try await api.post("/tasks", CaptureBody(title: "online"))
        #expect(captured.task.id == "mygvj5ep")
        #expect(store.pending.isEmpty)
    }

    @Test func aSheetOpenedBeforeItsCaptureSyncedSendsTheRealRevision() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        OfflineProtocol.reply = { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: APIError.self) { let _: TaskView = try await api.post("/tasks", CaptureBody(title: "x")) }
        let standIn = try #require(store.pending.first?.taskID)
        let data = Data(taskJSON.utf8)
        OfflineProtocol.reply = { _ in (201, data) }
        try await api.sync()
        let real = try API.decoder.decode(TaskView.self, from: data).task
        OfflineProtocol.reply = { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: APIError.self) {
            let _: TaskView = try await api.patch("/tasks/" + standIn, EditBody(title: "y", expectedRevision: 0))
        }
        #expect(store.pending.first?.path == "/tasks/" + real.id)
        #expect(store.pending.first?.expectedRevision == real.revision)
        #expect(store.pending.first?.base != nil)
    }

    @Test func missingViewDoesNotInventAResult() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        OfflineProtocol.reply = { _ in throw URLError(.notConnectedToInternet) }
        do {
            let _: TaskView = try await api.get("/tasks/never-seen")
            Issue.record("Invented offline result")
        } catch APIError.transport(let message) { #expect(message.contains("saved")) }
    }

    @Test func notFoundOnBrowsePreservesSavedSnapshots() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        try store.save(Data(taskJSON.utf8), path: "/tasks/id")
        OfflineProtocol.reply = { _ in (404, Data(#"{"error":"not_found","message":"Not found"}"#.utf8)) }
        do {
            let _: BrowseView = try await api.get("/browse")
            Issue.record("Expected notFound")
        } catch APIError.notFound { }
        #expect(store.cached("/tasks/id") != nil)
    }

    @Test func aServerThatIsBrieflyDownKeepsTheChangeWaiting() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        OfflineProtocol.reply = { _ in (503, Data("upstream connect error".utf8)) }
        do {
            let _: TaskView = try await api.post("/tasks", CaptureBody(title: "mid-deploy"))
            Issue.record("Reported success during an outage")
        } catch APIError.queued { }
        #expect(store.pending.map(\.problem) == [nil])
        #expect(store.offline)
    }

    @Test func aRefusedChangeGoesBackToTheFormNotTheOutbox() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        OfflineProtocol.reply = { _ in (400, Data(#"{"error":"invalid","message":"Can't understand time"}"#.utf8)) }
        do {
            let _: TaskView = try await api.patch("/tasks/id", EditBody(deadline: "blursday", expectedRevision: 1))
            Issue.record("Accepted an invalid date")
        } catch APIError.server(let message) { #expect(message == "Can't understand time") }
        #expect(store.pending.isEmpty)
    }

    @Test func aWaitingChangeSaysWhenItWasMade() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        OfflineProtocol.reply = { _ in throw URLError(.notConnectedToInternet) }
        do { let _: TaskView = try await api.post("/tasks/id/snooze", SnoozeBody(until: "tomorrow")) } catch APIError.queued { }
        let made = ISO8601DateFormatter().string(from: try #require(store.pending.first?.savedAt))
        let data = Data(taskJSON.utf8)
        OfflineProtocol.reply = { request in
            #expect(request.value(forHTTPHeaderField: "Tuit-As-Of") == made)
            return (200, data)
        }
        try await api.sync()
        #expect(store.pending.isEmpty)
    }
}
