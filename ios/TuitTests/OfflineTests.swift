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
    nonisolated(unsafe) static var asyncReply: (@Sendable (URLRequest) async throws -> (Int, Data))?
    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    nonisolated override func startLoading() {
        let request = self.request
        let client = self.client
        if let asyncReply = Self.asyncReply {
            Task.detached {
                do {
                    let (status, data) = try await asyncReply(request)
                    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            return
        }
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
        } catch APIError.forbidden { }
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

    @Test func queuedMutationPreservesForbiddenAndNotFoundErrors() async throws {
        let (api, store) = setup()
        defer { store.clear(); OfflineProtocol.reply = nil }
        try store.save(Data(taskJSON.utf8), path: "/tasks/id")
        OfflineProtocol.reply = { _ in (403, Data(#"{"error":"forbidden","message":"Private"}"#.utf8)) }
        do {
            let _: TaskView = try await api.post("/tasks/id/complete", CompleteBody(expectedRevision: 1))
            Issue.record("Expected forbidden")
        } catch APIError.forbidden(let message) {
            #expect(message == "Private")
        }
        #expect(store.pending.isEmpty)
        #expect(store.cached("/tasks/id") == nil)

        try store.save(Data(taskJSON.utf8), path: "/tasks/id")
        OfflineProtocol.reply = { _ in (404, Data(#"{"error":"not_found","message":"No task id"}"#.utf8)) }
        do {
            let _: TaskView = try await api.post("/tasks/id/complete", CompleteBody(expectedRevision: 1))
            Issue.record("Expected notFound")
        } catch APIError.notFound(let message) {
            #expect(message == "No task id")
        }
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

    // MARK: - Session authentication expiry recovery & isolation

    nonisolated private final class SessionFakeServer: @unchecked Sendable {
        private let lock = NSLock()
        let baseTaskJSON: String
        var networkOffline = false
        var expiredTokens: Set<String> = []
        var refreshShouldFail401 = false
        var apiShouldRejectExpiredAccess401 = false
        var gateNextAlexMe = false
        var currentTitle = "Original title"
        var currentRevision = 1
        var alphaMutations: [(user: String, title: String)] = []
        var betaMutations: [(user: String, title: String)] = []
        var createdTitles: [String] = []
        var patchedTitles: [String] = []

        init(baseTaskJSON: String) {
            self.baseTaskJSON = baseTaskJSON
        }

        func withLock<T>(_ body: (SessionFakeServer) throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body(self)
        }

        func taskViewData(id: String = "mygvj5ep", title: String = "Original title", revision: Int = 1) throws -> Data {
            var root = try JSONSerialization.jsonObject(with: Data(baseTaskJSON.utf8)) as! [String: Any]
            var task = root["task"] as! [String: Any]
            task["id"] = id
            task["title"] = title
            task["revision"] = revision
            root["task"] = task
            return try JSONSerialization.data(withJSONObject: root)
        }
    }

    private func makeSessionTestEnv() -> (storage: URL, defaults: UserDefaults, suiteName: String, urlSession: URLSession) {
        let storage = FileManager.default.temporaryDirectory.appending(path: "tuit-session-test-\(UUID())", directoryHint: .isDirectory)
        let suiteName = "tuit.session.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineProtocol.self]
        return (storage, defaults, suiteName, URLSession(configuration: config))
    }

    private func cleanupSessionTestEnv(storage: URL, suiteName: String) {
        OfflineProtocol.reply = nil
        OfflineProtocol.asyncReply = nil
        OfflineStore.resetAll(in: storage)
        try? FileManager.default.removeItem(at: storage)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        Credentials.clear()
        TuitGroup.savedServerURL = nil
        WidgetSnapshotStore.shared.clearAll()
    }

    nonisolated private static func requestBodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    nonisolated private static func meJSON(userId: String, name: String, agent: String? = nil) throws -> Data {
        let agentJSON = agent.map { #","agent":"\#($0)""# } ?? ""
        return Data(#"{"user":{"id":"\#(userId)","name":"\#(name)"},"can_write":true,"household":[{"id":"alex","name":"Alex"},{"id":"bob","name":"Bob"}],"agents":["claude"],"timezone":"Australia/Sydney"\#(agentJSON)}"#.utf8)
    }

    @Test func sessionPreservesPendingEditAcross401AndRelaunchWithAccountAndServerIsolation() async throws {
        let (storage, defaults, suiteName, urlSession) = makeSessionTestEnv()
        defer { cleanupSessionTestEnv(storage: storage, suiteName: suiteName) }

        let server = SessionFakeServer(baseTaskJSON: taskJSON)
        let tokenUsers: [String: String] = [
            "alex-token-1": "alex",
            "alex-token-2": "alex",
            "bob-token": "bob",
            "agent-token": "agent",
        ]

        OfflineProtocol.reply = { request in
            try server.withLock { s in
                if s.networkOffline { throw URLError(.notConnectedToInternet) }
                guard let url = request.url else { return (400, Data()) }
                let host = url.host() ?? ""
                let path = url.path()
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let token = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)) : ""
                guard let user = tokenUsers[token], !s.expiredTokens.contains(token) else {
                    return (401, Data(#"{"error":"unauthenticated","message":"Expired"}"#.utf8))
                }
                if path == "/api/me" {
                    if user == "agent" {
                        return (200, try Self.meJSON(userId: "alex", name: "Alex", agent: "claude"))
                    }
                    return (200, try Self.meJSON(userId: user, name: user.capitalized))
                }
                if request.httpMethod == "GET", path == "/api/tasks/mygvj5ep" {
                    return (200, try s.taskViewData(id: "mygvj5ep", title: s.currentTitle, revision: s.currentRevision))
                }
                if request.httpMethod == "PATCH", path == "/api/tasks/mygvj5ep" {
                    let body = Self.requestBodyData(request)
                    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                    let newTitle = json?["title"] as? String ?? ""
                    if host == "alpha.example" {
                        s.alphaMutations.append((user, newTitle))
                    } else if host == "beta.example" {
                        s.betaMutations.append((user, newTitle))
                    }
                    s.currentTitle = newTitle
                    s.currentRevision += 1
                    return (200, try s.taskViewData(id: "mygvj5ep", title: s.currentTitle, revision: s.currentRevision))
                }
                return (404, Data(#"{"error":"not_found","message":"Not found"}"#.utf8))
            }
        }

        // 1. Sign in as alex on alpha.example and queue an edit offline.
        let session = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        session.serverURL = "https://alpha.example"
        await session.signIn(withToken: "alex-token-1")
        #expect(session.isSignedIn)
        #expect(session.me?.user?.id == "alex")

        let loaded: TaskView = try await #require(session.api).get("/tasks/mygvj5ep")
        #expect(loaded.task.revision == 1)

        server.withLock { $0.networkOffline = true }
        do {
            let _: TaskView = try await #require(session.api).patch(
                "/tasks/mygvj5ep",
                EditBody(title: "Preserved offline edit", expectedRevision: 1)
            )
            Issue.record("Expected offline edit to queue")
        } catch APIError.queued { }
        #expect(session.offlineStore?.pending.count == 1)

        // 2. Come back online with an expired token -> syncPending hits final 401.
        server.withLock {
            $0.networkOffline = false
            $0.expiredTokens.insert("alex-token-1")
        }
        await session.syncPending()

        #expect(!session.isSignedIn)
        #expect(session.me == nil)
        #expect(session.offlineStore == nil)
        #expect(session.api == nil)
        #expect(server.withLock { $0.alphaMutations.isEmpty })
        #expect(WidgetSnapshotStore.shared.load(area: nil)?.signedIn == false)

        // Verify signed-out snapshots are deleted while preserved recovery file exists.
        let filesAfter401 = (try? FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)) ?? []
        #expect(filesAfter401.allSatisfy { !$0.lastPathComponent.hasPrefix("offline-") })
        #expect(filesAfter401.contains { $0.lastPathComponent.hasPrefix("pending-") })

        // 3. Relaunch while signed out: signed-out data stays hidden and edit stays retained.
        let relaunched = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        #expect(!relaunched.isSignedIn)
        #expect(relaunched.me == nil)
        #expect(relaunched.offlineStore == nil)
        #expect(relaunched.api == nil)

        // Bad token and agent token attempts fail and do not expose or discard alex's preserved edit.
        await relaunched.signIn(withToken: "alex-token-1")
        #expect(!relaunched.isSignedIn)
        #expect(relaunched.offlineStore == nil)
        await relaunched.signIn(withToken: "agent-token")
        #expect(!relaunched.isSignedIn)
        #expect(relaunched.offlineStore == nil)

        // 4. Different account (bob) on the SAME server (alpha.example) cannot see or replay it.
        await relaunched.signIn(withToken: "bob-token")
        #expect(relaunched.isSignedIn)
        #expect(relaunched.me?.user?.id == "bob")
        #expect(relaunched.offlineStore?.pending.isEmpty == true)
        await relaunched.syncPending()
        #expect(server.withLock { $0.alphaMutations.isEmpty })
        await relaunched.signOut()

        // 5. Same account (alex) on a DIFFERENT server (beta.example) cannot see or replay it.
        relaunched.serverURL = "https://beta.example"
        await relaunched.signIn(withToken: "alex-token-2")
        #expect(relaunched.isSignedIn)
        #expect(relaunched.me?.user?.id == "alex")
        #expect(relaunched.offlineStore?.pending.isEmpty == true)
        await relaunched.syncPending()
        #expect(server.withLock { $0.betaMutations.isEmpty })
        await relaunched.signOut()

        // 6. Same verified account (alex) on the SAME server (alpha.example) recovers and replays once.
        relaunched.serverURL = "https://alpha.example"
        await relaunched.signIn(withToken: "alex-token-2")
        #expect(relaunched.isSignedIn)
        #expect(relaunched.me?.user?.id == "alex")
        #expect(relaunched.offlineStore?.pending.count == 1)
        #expect(relaunched.offlineStore?.pending.first?.label.contains("Original title") == true)

        await relaunched.syncPending()
        #expect(relaunched.offlineStore?.pending.isEmpty == true)
        let recorded = server.withLock { $0.alphaMutations }
        #expect(recorded.count == 1)
        #expect(recorded.first?.user == "alex")
        #expect(recorded.first?.title == "Preserved offline edit")

        // 7. Another relaunch and re-sign-in does not replay or recover the edit again.
        let thirdLaunch = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        #expect(thirdLaunch.isSignedIn)
        await thirdLaunch.refreshMe()
        await thirdLaunch.syncPending()
        #expect(thirdLaunch.offlineStore?.pending.isEmpty == true)
        #expect(server.withLock { $0.alphaMutations.count == 1 })
    }

    @Test func sessionPreservesCaptureAndFollowUpEditAcrossOAuthRefresh401AndOrphanedKeychainClear() async throws {
        let (storage, defaults, suiteName, urlSession) = makeSessionTestEnv()
        defer { cleanupSessionTestEnv(storage: storage, suiteName: suiteName) }

        let server = SessionFakeServer(baseTaskJSON: taskJSON)

        OfflineProtocol.reply = { request in
            try server.withLock { s in
                if s.networkOffline { throw URLError(.notConnectedToInternet) }
                guard let url = request.url else { return (400, Data()) }
                let path = url.path()
                if path == "/token" {
                    if s.refreshShouldFail401 {
                        return (401, Data(#"{"error":"invalid_grant"}"#.utf8))
                    }
                    return (200, Data(#"{"access_token":"fresh-access","refresh_token":"fresh-refresh","expires_in":3600}"#.utf8))
                }
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                if s.apiShouldRejectExpiredAccess401 && auth != "Bearer fresh-access" {
                    return (401, Data(#"{"error":"unauthenticated","message":"Expired"}"#.utf8))
                }
                if path == "/api/me" {
                    return (200, try Self.meJSON(userId: "alex", name: "Alex"))
                }
                if request.httpMethod == "POST", path == "/api/tasks" {
                    let json = (try? JSONSerialization.jsonObject(with: Self.requestBodyData(request))) as? [String: Any]
                    let title = json?["title"] as? String ?? ""
                    s.createdTitles.append(title)
                    return (201, try s.taskViewData(id: "real-42", title: title, revision: 1))
                }
                if request.httpMethod == "PATCH", path == "/api/tasks/real-42" {
                    let json = (try? JSONSerialization.jsonObject(with: Self.requestBodyData(request))) as? [String: Any]
                    let title = json?["title"] as? String ?? ""
                    s.patchedTitles.append(title)
                    return (200, try s.taskViewData(id: "real-42", title: title, revision: 2))
                }
                return (404, Data(#"{"error":"not_found","message":"Not found"}"#.utf8))
            }
        }

        // Part A: OAuth Credentials.signedIn -> revoked access + 401 on refresh token during syncPending.
        let provider = IdentityProvider(
            authorizationEndpoint: URL(string: "https://id.example/authorize")!,
            tokenEndpoint: URL(string: "https://id.example/token")!
        )
        _ = try #require(Credentials.signedIn(provider, TokenGrant(
            accessToken: "initial-access",
            refreshToken: "old-refresh",
            expiresIn: 3600
        )))
        defaults.set("https://alpha.example", forKey: "tuit_server_url")

        let session = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        #expect(session.isSignedIn)
        await session.refreshMe()
        #expect(session.me?.user?.id == "alex")

        // Queue a capture + follow-up edit offline.
        server.withLock { $0.networkOffline = true }
        do {
            let _: TaskView = try await #require(session.api).post("/tasks", CaptureBody(title: "Captured before 401"))
            Issue.record("Expected capture to queue")
        } catch APIError.queued { }
        let localId = try #require(session.offlineStore?.pending.first?.taskID)
        do {
            let _: TaskView = try await #require(session.api).patch(
                "/tasks/\(localId)",
                EditBody(title: "Edited before 401", expectedRevision: 0)
            )
            Issue.record("Expected follow-up edit to queue")
        } catch APIError.queued { }
        #expect(session.offlineStore?.pending.count == 2)

        // Restore connection with 401 on access token and 401 on OAuth refresh.
        server.withLock {
            $0.networkOffline = false
            $0.refreshShouldFail401 = true
            $0.apiShouldRejectExpiredAccess401 = true
        }
        await session.syncPending()
        #expect(!session.isSignedIn)
        #expect(Credentials.stored() == nil)
        #expect(server.withLock { $0.createdTitles.isEmpty })

        // Relaunch while signed out, then sign in with fresh OAuth grant and verify both replay in order.
        let relaunched = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        #expect(!relaunched.isSignedIn)
        #expect(relaunched.offlineStore == nil)

        server.withLock {
            $0.refreshShouldFail401 = false
            $0.apiShouldRejectExpiredAccess401 = false
        }
        _ = try #require(Credentials.signedIn(provider, TokenGrant(
            accessToken: "fresh-access",
            refreshToken: "new-refresh",
            expiresIn: 3600
        )))
        let signedBackIn = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        await signedBackIn.refreshMe()
        #expect(signedBackIn.offlineStore?.pending.count == 2)
        await signedBackIn.syncPending()
        #expect(signedBackIn.offlineStore?.pending.isEmpty == true)
        #expect(server.withLock { $0.createdTitles } == ["Captured before 401"])
        #expect(server.withLock { $0.patchedTitles } == ["Edited before 401"])

        // Part B: Background/widget Credentials.clear() before Session sees 401 -> cold launch rescues orphaned file.
        server.withLock { $0.networkOffline = true }
        do {
            let _: TaskView = try await #require(signedBackIn.api).patch(
                "/tasks/real-42",
                EditBody(title: "Widget cleared keychain", expectedRevision: 2)
            )
        } catch APIError.queued { }
        #expect(signedBackIn.offlineStore?.pending.count == 1)

        // Simulate widget/background extension clearing Keychain while app is terminated.
        Credentials.clear()
        let coldSignedOut = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        #expect(!coldSignedOut.isSignedIn)
        #expect(coldSignedOut.offlineStore == nil)
        let filesAfterRescue = (try? FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)) ?? []
        #expect(filesAfterRescue.allSatisfy { !$0.lastPathComponent.hasPrefix("offline-") })
        #expect(filesAfterRescue.contains { $0.lastPathComponent.hasPrefix("pending-") })

        // Re-sign-in as alex on alpha.example recovers the rescued edit once.
        server.withLock { $0.networkOffline = false }
        await coldSignedOut.signIn(withToken: "fresh-access")
        #expect(coldSignedOut.offlineStore?.pending.count == 1)
        await coldSignedOut.syncPending()
        #expect(coldSignedOut.offlineStore?.pending.isEmpty == true)
        #expect(server.withLock { $0.patchedTitles } == ["Edited before 401", "Widget cleared keychain"])
    }

    @Test func sessionDeliberateSignOutDiscardsPendingEdits() async throws {
        let (storage, defaults, suiteName, urlSession) = makeSessionTestEnv()
        defer { cleanupSessionTestEnv(storage: storage, suiteName: suiteName) }

        let server = SessionFakeServer(baseTaskJSON: taskJSON)
        OfflineProtocol.reply = { request in
            try server.withLock { s in
                if s.networkOffline { throw URLError(.notConnectedToInternet) }
                let path = request.url?.path() ?? ""
                if path == "/api/me" { return (200, try Self.meJSON(userId: "alex", name: "Alex")) }
                if request.httpMethod == "PATCH" {
                    s.patchedTitles.append("discarded")
                    return (200, try s.taskViewData())
                }
                return (404, Data())
            }
        }

        let session = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        session.serverURL = "https://alpha.example"
        await session.signIn(withToken: "alex-token")
        server.withLock { $0.networkOffline = true }
        do {
            let _: TaskView = try await #require(session.api).patch(
                "/tasks/mygvj5ep",
                EditBody(title: "Should be discarded", expectedRevision: 1)
            )
        } catch APIError.queued { }
        #expect(session.offlineStore?.pending.count == 1)

        server.withLock { $0.networkOffline = false }
        await session.signOut()
        #expect(!session.isSignedIn)
        #expect(session.offlineStore == nil)

        let relaunched = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        await relaunched.signIn(withToken: "alex-token")
        #expect(relaunched.offlineStore?.pending.isEmpty == true)
        await relaunched.syncPending()
        #expect(server.withLock { $0.patchedTitles.isEmpty })
    }

    @Test func sessionNetworkLossPreservesSignedInOfflineState() async throws {
        let (storage, defaults, suiteName, urlSession) = makeSessionTestEnv()
        defer { cleanupSessionTestEnv(storage: storage, suiteName: suiteName) }

        let server = SessionFakeServer(baseTaskJSON: taskJSON)
        OfflineProtocol.reply = { request in
            try server.withLock { s in
                if s.networkOffline { throw URLError(.notConnectedToInternet) }
                let path = request.url?.path() ?? ""
                if path == "/api/me" { return (200, try Self.meJSON(userId: "alex", name: "Alex")) }
                if request.httpMethod == "PATCH" {
                    s.patchedTitles.append("offline-survived")
                    return (200, try s.taskViewData(title: "Offline survived", revision: 2))
                }
                return (404, Data())
            }
        }

        let session = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        session.serverURL = "https://alpha.example"
        await session.signIn(withToken: "alex-token")

        server.withLock { $0.networkOffline = true }
        do {
            let _: TaskView = try await #require(session.api).patch(
                "/tasks/mygvj5ep",
                EditBody(title: "Offline survived", expectedRevision: 1)
            )
        } catch APIError.queued { }

        await session.syncPending()
        #expect(session.isSignedIn)
        #expect(session.offlineStore?.offline == true)
        #expect(session.offlineStore?.pending.count == 1)

        // Relaunch while still offline: stays signed in with cached /me and pending edit.
        let relaunched = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        #expect(relaunched.isSignedIn)
        #expect(relaunched.me?.user?.id == "alex")
        #expect(relaunched.offlineStore?.pending.count == 1)

        server.withLock { $0.networkOffline = false }
        await relaunched.syncPending()
        #expect(relaunched.offlineStore?.pending.isEmpty == true)
        #expect(server.withLock { $0.patchedTitles } == ["offline-survived"])
    }

    nonisolated private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var released = false
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func waitForEntry() async {
            await withCheckedContinuation { cont in
                lock.lock()
                if entered {
                    lock.unlock()
                    cont.resume()
                } else {
                    enteredWaiter = cont
                    lock.unlock()
                }
            }
        }

        func pauseHere() async {
            let waiterToResume: CheckedContinuation<Void, Never>? = {
                lock.lock()
                defer { lock.unlock() }
                entered = true
                let w = enteredWaiter
                enteredWaiter = nil
                return w
            }()
            waiterToResume?.resume()

            await withCheckedContinuation { cont in
                lock.lock()
                if released {
                    lock.unlock()
                    cont.resume()
                } else {
                    releaseWaiter = cont
                    lock.unlock()
                }
            }
        }

        func release() {
            let waiterToResume: CheckedContinuation<Void, Never>? = {
                lock.lock()
                defer { lock.unlock() }
                released = true
                let w = releaseWaiter
                releaseWaiter = nil
                return w
            }()
            waiterToResume?.resume()
        }
    }

    @Test func sessionIgnoresStaleInFlightRefreshMeAfterAuthExpiryAndAccountSwitch() async throws {
        let (storage, defaults, suiteName, urlSession) = makeSessionTestEnv()
        defer { cleanupSessionTestEnv(storage: storage, suiteName: suiteName) }

        let server = SessionFakeServer(baseTaskJSON: taskJSON)
        let gate = AsyncGate()

        OfflineProtocol.asyncReply = { request in
            let path = request.url?.path() ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            let token = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)) : ""
            if path == "/api/me", token == "alex-token" {
                let shouldGate = server.withLock { s in
                    if s.gateNextAlexMe {
                        s.gateNextAlexMe = false
                        return true
                    }
                    return false
                }
                if shouldGate {
                    await gate.pauseHere()
                }
                return (200, try Self.meJSON(userId: "alex", name: "Alex"))
            }
            return try server.withLock { s in
                if s.networkOffline { throw URLError(.notConnectedToInternet) }
                if s.expiredTokens.contains(token) {
                    return (401, Data(#"{"error":"unauthenticated","message":"Expired"}"#.utf8))
                }
                if path == "/api/me", token == "bob-token" {
                    return (200, try Self.meJSON(userId: "bob", name: "Bob"))
                }
                if request.httpMethod == "PATCH", path == "/api/tasks/mygvj5ep" {
                    let json = (try? JSONSerialization.jsonObject(with: Self.requestBodyData(request))) as? [String: Any]
                    let title = json?["title"] as? String ?? ""
                    s.alphaMutations.append((token == "bob-token" ? "bob" : "alex", title))
                    return (200, try s.taskViewData(title: title, revision: 2))
                }
                return (404, Data())
            }
        }

        let session = Session(storageDirectory: storage, userDefaults: defaults, urlSession: urlSession)
        session.serverURL = "https://alpha.example"
        await session.signIn(withToken: "alex-token")
        #expect(session.me?.user?.id == "alex")

        // Queue an offline edit for alex.
        server.withLock { $0.networkOffline = true }
        do {
            let _: TaskView = try await #require(session.api).patch(
                "/tasks/mygvj5ep",
                EditBody(title: "Alex edit during race", expectedRevision: 1)
            )
        } catch APIError.queued { }
        #expect(session.offlineStore?.pending.count == 1)

        // Start an in-flight online refreshMe() for alex, hold it open on the fake server, then expire alex's session.
        session.offlineStore?.setOffline(false)
        server.withLock {
            $0.gateNextAlexMe = true
            $0.networkOffline = false
        }
        let staleRefresh = Task { await session.refreshMe() }
        await gate.waitForEntry()

        server.withLock { $0.expiredTokens.insert("alex-token") }
        await session.syncPending()
        #expect(!session.isSignedIn)

        // Sign in as bob on the same server before alex's in-flight /me completes.
        await session.signIn(withToken: "bob-token")
        #expect(session.isSignedIn)
        #expect(session.me?.user?.id == "bob")
        #expect(session.offlineStore?.pending.isEmpty == true)

        // Let alex's stale /me finish: must NOT overwrite bob's `me` or import alex's pending edit into bob's store.
        gate.release()
        await staleRefresh.value
        #expect(session.me?.user?.id == "bob")
        #expect(session.offlineStore?.pending.isEmpty == true)
        await session.syncPending()
        #expect(server.withLock { $0.alphaMutations.isEmpty })

        // When bob signs out and alex signs back in, alex still recovers and replays alex's edit once.
        await session.signOut()
        server.withLock { $0.expiredTokens.remove("alex-token") }
        await session.signIn(withToken: "alex-token")
        #expect(session.me?.user?.id == "alex")
        #expect(session.offlineStore?.pending.count == 1)
        await session.syncPending()
        #expect(session.offlineStore?.pending.isEmpty == true)
        let mutations = server.withLock { $0.alphaMutations }
        #expect(mutations.count == 1)
        #expect(mutations.first?.user == "alex")
        #expect(mutations.first?.title == "Alex edit during race")
    }
}
