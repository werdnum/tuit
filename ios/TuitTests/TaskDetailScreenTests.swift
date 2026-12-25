import Foundation
import Testing
@testable import Tuit

nonisolated private final class TaskDetailTransport: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: Handler?
    nonisolated(unsafe) private static var _activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    static func setHandler(_ handler: Handler?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    private static func currentHandler() -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        return _handler
    }

    private static func storeTask(_ task: Task<Void, Never>, for proto: TaskDetailTransport) {
        lock.lock()
        _activeTasks[ObjectIdentifier(proto)] = task
        lock.unlock()
    }

    private static func takeTask(for proto: TaskDetailTransport) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return _activeTasks.removeValue(forKey: ObjectIdentifier(proto))
    }

    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    nonisolated override func startLoading() {
        guard let handler = Self.currentHandler() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let req = request
        let task = Task { @Sendable [weak self] in
            guard let self else { return }
            do {
                let (status, data) = try await handler(req)
                guard !Task.isCancelled else { return }
                let response = HTTPURLResponse(
                    url: req.url!,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !Task.isCancelled else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
        Self.storeTask(task, for: self)
    }

    nonisolated override func stopLoading() {
        Self.takeTask(for: self)?.cancel()
    }
}

nonisolated private final class DetailHeldRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var requestContinuation: CheckedContinuation<URLRequest, Never>?
    private var arrivedRequest: URLRequest?
    private var responseContinuation: CheckedContinuation<(Int, Data), Error>?
    private var pendingResult: Result<(Int, Data), Error>?

    func handle(_ request: URLRequest) async throws -> (Int, Data) {
        try await withCheckedThrowingContinuation { cont in
            let waiter: CheckedContinuation<URLRequest, Never>? = lock.withLock {
                if let result = pendingResult {
                    pendingResult = nil
                    cont.resume(with: result)
                    return nil
                }
                responseContinuation = cont
                if let reqWaiter = requestContinuation {
                    requestContinuation = nil
                    return reqWaiter
                }
                arrivedRequest = request
                return nil
            }
            waiter?.resume(returning: request)
        }
    }

    func waitUntilArrived() async -> URLRequest {
        let existing: URLRequest? = lock.withLock {
            defer { arrivedRequest = nil }
            return arrivedRequest
        }
        if let existing { return existing }
        return await withCheckedContinuation { cont in
            lock.lock()
            if let existing = arrivedRequest {
                arrivedRequest = nil
                lock.unlock()
                cont.resume(returning: existing)
            } else {
                requestContinuation = cont
                lock.unlock()
            }
        }
    }

    func resume(status: Int, data: Data) {
        finish(.success((status, data)))
    }

    func resume(throwing error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<(Int, Data), Error>) {
        let cont: CheckedContinuation<(Int, Data), Error>? = lock.withLock {
            if let existing = responseContinuation {
                responseContinuation = nil
                return existing
            }
            pendingResult = result
            return nil
        }
        cont?.resume(with: result)
    }
}

@Suite(.serialized) @MainActor
struct TaskDetailScreenTests {
    private struct Fixture {
        let storageDir: URL
        let widgetDir: URL
        let suiteName: String
        let session: Session
        let model: TaskDetailScreenModel

        var store: OfflineStore { session.offlineStore! }

        func cleanup() {
            TaskDetailTransport.setHandler(nil)
            OfflineStore.resetAll(in: storageDir)
            try? FileManager.default.removeItem(at: storageDir)
            try? FileManager.default.removeItem(at: widgetDir)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
    }

    private func makeFixture(server: String = "https://task-detail-tests.example") -> Fixture {
        let storageDir = FileManager.default.temporaryDirectory
            .appending(path: "task-detail-storage-\(UUID())", directoryHint: .isDirectory)
        let widgetDir = FileManager.default.temporaryDirectory
            .appending(path: "task-detail-widgets-\(UUID())", directoryHint: .isDirectory)
        let suiteName = "tuit.taskdetail.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TaskDetailTransport.self]
        let urlSession = URLSession(configuration: config)
        let widgetStore = WidgetSnapshotStore(directory: widgetDir)
        let session = Session(
            storageDirectory: storageDir,
            userDefaults: defaults,
            urlSession: urlSession,
            widgetSnapshotStore: widgetStore,
            initialCredentials: .debug("task-detail-test-token")
        )
        session.serverURL = server
        return Fixture(
            storageDir: storageDir,
            widgetDir: widgetDir,
            suiteName: suiteName,
            session: session,
            model: TaskDetailScreenModel()
        )
    }

    private func sampleTaskViewData(id: String = "t1", title: String = "Private dentist note") throws -> Data {
        let task = TaskItem(
            id: id,
            title: title,
            brief: "Confidential details",
            nextAction: "Call back",
            doneMeans: "Confirmed",
            owner: "sam",
            visibility: "household",
            nextActor: .user("alex"),
            actorSince: "2026-10-01T00:00:00Z",
            state: "open",
            closeReason: "",
            closedAt: nil,
            waiting: nil,
            availableFrom: nil,
            target: nil,
            deadline: nil,
            expires: nil,
            area: "home",
            requires: [],
            prefers: [],
            recurrence: nil,
            attachments: [],
            openParts: nil,
            lastDoneAt: nil,
            lastSkipAt: nil,
            claim: nil,
            revision: 3,
            createdAt: "2026-10-01T00:00:00Z",
            updatedAt: "2026-10-01T00:00:00Z",
            createdBy: Author(user: "sam", agent: nil)
        )
        let activity = [
            ActivityEntry(
                id: 1,
                kind: "note",
                body: "Cached history entry",
                happenedAt: "2026-10-01T00:00:00Z",
                recordedAt: "2026-10-01T00:00:00Z",
                author: Author(user: "sam", agent: nil)
            ),
        ]
        let view = TaskView(
            task: task,
            status: TaskStatus(
                available: true,
                held: nil,
                label: "",
                urgent: nil,
                followUpDue: false,
                claimLapsed: false,
                routine: nil,
                snoozedUntil: nil,
                pinned: false
            ),
            activity: activity
        )
        return try API.encoder.encode(view)
    }

    @Test func authoritative403ClearsPreloadedCachedTaskAndControls() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t403", title: "Cached private task")
        try f.store.save(taskData, path: "/tasks/t403")
        f.model.sheet = .edit
        f.model.confirmClose = "shelved"
        f.model.confirmDone = true

        let gate = DetailHeldRequestGate()
        TaskDetailTransport.setHandler { req in
            try await gate.handle(req)
        }

        let loadTask = Task { @MainActor in
            await f.model.load(taskId: "t403", session: f.session)
        }
        _ = await gate.waitUntilArrived()

        // While the request is in flight, the disk snapshot populates the screen.
        #expect(f.model.view?.task.title == "Cached private task")
        #expect(f.model.view?.activity?.first?.body == "Cached history entry")

        gate.resume(status: 403, data: Data(#"{"error":"forbidden","message":"Access withdrawn"}"#.utf8))
        await loadTask.value

        #expect(f.model.view == nil)
        #expect(f.model.sheet == nil)
        #expect(f.model.confirmClose == nil)
        #expect(!f.model.confirmDone)
        #expect(f.model.error == "Access withdrawn")
        #expect(f.model.unavailable == .accessDenied("Access withdrawn"))
        #expect(f.store.cached("/tasks/t403") == nil)
        #expect(!f.store.offline)
    }

    @Test func authoritative404ClearsPreloadedCachedTaskAndControls() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t404", title: "Made private by owner")
        try f.store.save(taskData, path: "/tasks/t404")
        f.model.sheet = .note
        f.model.confirmDone = true

        let gate = DetailHeldRequestGate()
        TaskDetailTransport.setHandler { req in
            try await gate.handle(req)
        }

        let loadTask = Task { @MainActor in
            await f.model.load(taskId: "t404", session: f.session)
        }
        _ = await gate.waitUntilArrived()

        #expect(f.model.view?.task.title == "Made private by owner")
        #expect(f.model.view?.activity?.count == 1)

        gate.resume(status: 404, data: Data(#"{"error":"not_found","message":"No task t404"}"#.utf8))
        await loadTask.value

        #expect(f.model.view == nil)
        #expect(f.model.sheet == nil)
        #expect(f.model.confirmClose == nil)
        #expect(!f.model.confirmDone)
        #expect(f.model.error == "No task t404")
        #expect(f.model.unavailable == .accessDenied("No task t404"))
        #expect(f.store.cached("/tasks/t404") == nil)
        #expect(!f.store.offline)
    }

    @Test func genuineNetworkOutageKeepsCachedTaskDetailHistoryAndControls() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t-offline", title: "Flight checklist")
        try f.store.save(taskData, path: "/tasks/t-offline")

        TaskDetailTransport.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }

        await f.model.load(taskId: "t-offline", session: f.session)

        #expect(f.model.view?.task.title == "Flight checklist")
        #expect(f.model.view?.activity?.first?.body == "Cached history entry")
        #expect(f.model.error == nil)
        #expect(f.model.unavailable == nil)
        #expect(f.store.offline)
        #expect(f.store.cached("/tasks/t-offline") != nil)

        // Subsequent reads while offline continue serving the cached snapshot.
        await f.model.load(taskId: "t-offline", session: f.session)
        #expect(f.model.view?.task.title == "Flight checklist")
        #expect(f.model.error == nil)
    }

    @Test func transient503OutageKeepsCachedTaskWhile500ShowsBannerWithoutHidingCache() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t-transient", title: "Transient outage task")
        try f.store.save(taskData, path: "/tasks/t-transient")

        TaskDetailTransport.setHandler { _ in
            (503, Data("upstream connect error".utf8))
        }
        await f.model.load(taskId: "t-transient", session: f.session)

        #expect(f.model.view?.task.title == "Transient outage task")
        #expect(f.model.error == nil)
        #expect(f.model.unavailable == nil)
        #expect(f.store.offline)

        // When back online, a non-access-denial 500 surfaces an error without wiping the cache.
        f.store.setOffline(false)
        TaskDetailTransport.setHandler { _ in
            (500, Data(#"{"error":"internal","message":"Database hiccup"}"#.utf8))
        }
        await f.model.load(taskId: "t-transient", session: f.session)

        #expect(f.model.view?.task.title == "Transient outage task")
        #expect(f.model.error == "Database hiccup")
        #expect(f.model.unavailable == nil)
        #expect(f.store.cached("/tasks/t-transient") != nil)
    }

    @Test func reloadAfterOnlineLoadClearsViewOn404AndMutateClearsOn403() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t-live", title: "Live task")
        TaskDetailTransport.setHandler { _ in (200, taskData) }

        await f.model.load(taskId: "t-live", session: f.session)
        #expect(f.model.view?.task.title == "Live task")

        // Subsequent refresh returns 404 -> cached detail and open sheets are removed.
        f.model.sheet = .handOff
        TaskDetailTransport.setHandler { _ in
            (404, Data(#"{"error":"not_found","message":"No task t-live"}"#.utf8))
        }
        await f.model.load(taskId: "t-live", session: f.session)
        #expect(f.model.view == nil)
        #expect(f.model.sheet == nil)
        #expect(f.model.unavailable == .accessDenied("No task t-live"))

        // Re-populate, then have mutate receive 403 while the follow-up GET drops offline.
        TaskDetailTransport.setHandler { _ in (200, taskData) }
        await f.model.load(taskId: "t-live", session: f.session)
        #expect(f.model.view?.task.title == "Live task")

        TaskDetailTransport.setHandler { req in
            if req.httpMethod == "POST" {
                return (403, Data(#"{"error":"forbidden","message":"Revoked"}"#.utf8))
            }
            throw URLError(.networkConnectionLost)
        }
        await f.model.mutate(taskId: "t-live", session: f.session) { api, task in
            try await api.post("/tasks/\(task.id)/complete", CompleteBody(expectedRevision: task.revision))
        }

        #expect(f.model.view == nil)
        #expect(f.model.unavailable == .accessDenied("Revoked"))
        #expect(f.model.error == "Revoked")
        #expect(f.store.cached("/tasks/t-live") == nil)
    }

    @Test func uncachedTaskOfflineShowsNotSavedMessage() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        TaskDetailTransport.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }
        await f.model.load(taskId: "never-saved", session: f.session)

        #expect(f.model.view == nil)
        #expect(f.store.offline)
        if case .notSaved(let message) = f.model.unavailable {
            #expect(message.contains("saved"))
        } else {
            Issue.record("Expected .notSaved unavailable state")
        }
    }

    @Test func staleInFlightLoadDoesNotOverwriteNewer403Withdrawal() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t-race", title: "Racing task")
        try f.store.save(taskData, path: "/tasks/t-race")

        let firstGate = DetailHeldRequestGate()
        let callLock = NSLock()
        nonisolated(unsafe) var callCount = 0
        TaskDetailTransport.setHandler { req in
            let index = callLock.withLock {
                callCount += 1
                return callCount
            }
            if index == 1 {
                return try await firstGate.handle(req)
            }
            return (403, Data(#"{"error":"forbidden","message":"Access withdrawn"}"#.utf8))
        }

        let firstLoad = Task { @MainActor in
            await f.model.load(taskId: "t-race", session: f.session)
        }
        _ = await firstGate.waitUntilArrived()

        await f.model.load(taskId: "t-race", session: f.session)
        #expect(f.model.view == nil)
        #expect(f.model.unavailable == .accessDenied("Access withdrawn"))

        // Stale first response arrives late with 200 and must be ignored.
        firstGate.resume(status: 200, data: taskData)
        await firstLoad.value

        #expect(f.model.view == nil)
        #expect(f.model.unavailable == .accessDenied("Access withdrawn"))
        #expect(f.model.error == "Access withdrawn")
    }

    @Test func inFlightLoadDoesNotRepopulateAfterMutation403() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = try sampleTaskViewData(id: "t-mut-race", title: "Mutation race task")
        try f.store.save(taskData, path: "/tasks/t-mut-race")

        let getGate = DetailHeldRequestGate()
        TaskDetailTransport.setHandler { req in
            if req.httpMethod == "POST" {
                return (403, Data(#"{"error":"forbidden","message":"Access withdrawn"}"#.utf8))
            }
            return try await getGate.handle(req)
        }

        let loadTask = Task { @MainActor in
            await f.model.load(taskId: "t-mut-race", session: f.session)
        }
        _ = await getGate.waitUntilArrived()
        #expect(f.model.view?.task.title == "Mutation race task")

        await f.model.mutate(taskId: "t-mut-race", session: f.session) { api, task in
            try await api.post("/tasks/\(task.id)/complete", CompleteBody(expectedRevision: task.revision))
        }
        #expect(f.model.view == nil)
        #expect(f.model.unavailable == .accessDenied("Access withdrawn"))

        // Stale GET response from before the 403 mutation must not repopulate the screen.
        getGate.resume(status: 200, data: taskData)
        await loadTask.value

        #expect(f.model.view == nil)
        #expect(f.model.unavailable == .accessDenied("Access withdrawn"))
        #expect(f.model.error == "Access withdrawn")
    }
}
