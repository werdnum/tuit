import Foundation
import Testing
@testable import Tuit

@MainActor
struct TaskDetailScreenTests {
    private struct Fixture {
        let host: String
        let storageDir: URL
        let widgetDir: URL
        let suiteName: String
        let session: Session
        let model: TaskDetailScreenModel

        var store: OfflineStore { session.offlineStore! }

        func setHandler(_ handler: NowScreenTransport.Handler?) {
            NowScreenTransport.setHandler(handler, forHost: host)
        }

        func cleanup() {
            NowScreenTransport.setHandler(nil, forHost: host)
            OfflineStore.resetAll(in: storageDir)
            try? FileManager.default.removeItem(at: storageDir)
            try? FileManager.default.removeItem(at: widgetDir)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
    }

    private func makeFixture() -> Fixture {
        let host = "task-detail-\(UUID().uuidString).example"
        let storageDir = FileManager.default.temporaryDirectory
            .appending(path: "task-detail-storage-\(UUID())", directoryHint: .isDirectory)
        let widgetDir = FileManager.default.temporaryDirectory
            .appending(path: "task-detail-widgets-\(UUID())", directoryHint: .isDirectory)
        let suiteName = "tuit.taskdetail.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NowScreenTransport.self]
        let session = Session(
            storageDirectory: storageDir,
            userDefaults: defaults,
            urlSession: URLSession(configuration: config),
            widgetSnapshotStore: WidgetSnapshotStore(directory: widgetDir),
            initialCredentials: .debug("task-detail-test-token")
        )
        session.serverURL = "https://\(host)"
        return Fixture(
            host: host,
            storageDir: storageDir,
            widgetDir: widgetDir,
            suiteName: suiteName,
            session: session,
            model: TaskDetailScreenModel()
        )
    }

    @Test func authoritative403ClearsCachedTaskAndControls() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = Data(taskJSON.utf8)
        try f.store.save(taskData, path: "/tasks/mygvj5ep")
        f.model.sheet = .edit
        f.model.confirmClose = "shelved"
        f.model.confirmDone = true

        let gate = HeldRequestGate()
        f.setHandler { req in try await gate.handle(req) }

        let loadTask = Task { @MainActor in
            await f.model.load(taskId: "mygvj5ep", session: f.session)
        }
        _ = await gate.waitUntilArrived()

        #expect(f.model.view?.task.title == "ring the vet about Milo")
        #expect(f.model.view?.activity?.contains { $0.body == "Called, no answer" } == true)

        gate.resume(status: 403, data: Data(#"{"error":"forbidden","message":"Access withdrawn"}"#.utf8))
        await loadTask.value

        #expect(f.model.view == nil)
        #expect(f.model.sheet == nil)
        #expect(f.model.confirmClose == nil)
        #expect(!f.model.confirmDone)
        #expect(f.model.accessDenied)
        #expect(f.model.error == "Access withdrawn")
        #expect(f.store.cached("/tasks/mygvj5ep") == nil)
        #expect(!f.store.offline)
    }

    @Test func authoritative404ClearsCachedTaskAndControls() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = Data(taskJSON.utf8)
        try f.store.save(taskData, path: "/tasks/mygvj5ep")
        f.model.sheet = .note
        f.model.confirmDone = true

        let gate = HeldRequestGate()
        f.setHandler { req in try await gate.handle(req) }

        let loadTask = Task { @MainActor in
            await f.model.load(taskId: "mygvj5ep", session: f.session)
        }
        _ = await gate.waitUntilArrived()

        #expect(f.model.view?.task.title == "ring the vet about Milo")
        #expect(f.model.view?.activity?.count == 2)

        gate.resume(status: 404, data: Data(#"{"error":"not_found","message":"No task mygvj5ep"}"#.utf8))
        await loadTask.value

        #expect(f.model.view == nil)
        #expect(f.model.sheet == nil)
        #expect(f.model.confirmClose == nil)
        #expect(!f.model.confirmDone)
        #expect(f.model.accessDenied)
        #expect(f.model.error == "No task mygvj5ep")
        #expect(f.store.cached("/tasks/mygvj5ep") == nil)
        #expect(!f.store.offline)
    }

    @Test func genuineNetworkOutagePreservesCachedTaskReads() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        try f.store.save(Data(taskJSON.utf8), path: "/tasks/mygvj5ep")
        f.setHandler { _ in throw URLError(.notConnectedToInternet) }

        await f.model.load(taskId: "mygvj5ep", session: f.session)

        #expect(f.model.view?.task.title == "ring the vet about Milo")
        #expect(f.model.view?.activity?.contains { $0.body == "Called, no answer" } == true)
        #expect(!f.model.accessDenied)
        #expect(f.model.error == nil)
        #expect(f.store.offline)
        #expect(f.store.cached("/tasks/mygvj5ep") != nil)

        // Subsequent reads while offline continue serving the cached snapshot.
        await f.model.load(taskId: "mygvj5ep", session: f.session)
        #expect(f.model.view?.task.title == "ring the vet about Milo")
        #expect(f.model.error == nil)
    }

    @Test func staleInFlightLoadDoesNotRestoreAfter403() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = Data(taskJSON.utf8)
        try f.store.save(taskData, path: "/tasks/mygvj5ep")

        let firstGate = HeldRequestGate()
        let callLock = NSLock()
        nonisolated(unsafe) var callCount = 0
        f.setHandler { req in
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
            await f.model.load(taskId: "mygvj5ep", session: f.session)
        }
        _ = await firstGate.waitUntilArrived()

        await f.model.load(taskId: "mygvj5ep", session: f.session)
        #expect(f.model.view == nil)
        #expect(f.model.accessDenied)

        firstGate.resume(status: 200, data: taskData)
        await firstLoad.value

        #expect(f.model.view == nil)
        #expect(f.model.accessDenied)
        #expect(f.model.error == "Access withdrawn")
    }

    @Test func inFlightLoadDoesNotRepopulateAfterMutation403() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let taskData = Data(taskJSON.utf8)
        try f.store.save(taskData, path: "/tasks/mygvj5ep")

        let getGate = HeldRequestGate()
        f.setHandler { req in
            if req.httpMethod == "POST" {
                return (403, Data(#"{"error":"forbidden","message":"Access withdrawn"}"#.utf8))
            }
            return try await getGate.handle(req)
        }

        let loadTask = Task { @MainActor in
            await f.model.load(taskId: "mygvj5ep", session: f.session)
        }
        _ = await getGate.waitUntilArrived()
        #expect(f.model.view?.task.title == "ring the vet about Milo")

        await f.model.mutate(taskId: "mygvj5ep", session: f.session) { api, task in
            try await api.post("/tasks/\(task.id)/complete", CompleteBody(expectedRevision: task.revision))
        }
        #expect(f.model.view == nil)
        #expect(f.model.accessDenied)

        getGate.resume(status: 200, data: taskData)
        await loadTask.value

        #expect(f.model.view == nil)
        #expect(f.model.accessDenied)
        #expect(f.model.error == "Access withdrawn")
    }
}
