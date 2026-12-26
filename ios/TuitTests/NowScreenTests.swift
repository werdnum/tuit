import Foundation
import Testing
@testable import Tuit

nonisolated final class NowScreenTransport: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: Handler?
    nonisolated(unsafe) private static var _handlersByHost: [String: Handler] = [:]
    nonisolated(unsafe) private static var _activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    static func setHandler(_ handler: Handler?, forHost host: String? = nil) {
        lock.lock()
        if let host {
            _handlersByHost[host] = handler
        } else {
            _handler = handler
        }
        lock.unlock()
    }

    private static func currentHandler(for request: URLRequest) -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        if let host = request.url?.host(), let handler = _handlersByHost[host] {
            return handler
        }
        return _handler
    }

    private static func storeTask(_ task: Task<Void, Never>, for proto: NowScreenTransport) {
        lock.lock()
        _activeTasks[ObjectIdentifier(proto)] = task
        lock.unlock()
    }

    private static func takeTask(for proto: NowScreenTransport) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return _activeTasks.removeValue(forKey: ObjectIdentifier(proto))
    }

    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    nonisolated override func startLoading() {
        guard let handler = Self.currentHandler(for: request) else {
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

nonisolated final class HeldRequestGate: @unchecked Sendable {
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

nonisolated private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ value: Element) {
        lock.withLock { storage.append(value) }
    }

    var values: [Element] {
        lock.withLock { storage }
    }
}

@Suite(.serialized) @MainActor
struct NowScreenTests {
    private struct Fixture {
        let storageDir: URL
        let widgetDir: URL
        let suiteName: String
        let session: Session
        let widgetStore: WidgetSnapshotStore
        let navigation: AppNavigation
        let model: NowScreenModel

        var store: OfflineStore { session.offlineStore! }

        func cleanup() {
            NowScreenTransport.setHandler(nil)
            OfflineStore.resetAll(in: storageDir)
            try? FileManager.default.removeItem(at: storageDir)
            try? FileManager.default.removeItem(at: widgetDir)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
    }

    private func makeFixture(server: String = "https://now-screen-tests.example") -> Fixture {
        let storageDir = FileManager.default.temporaryDirectory
            .appending(path: "now-screen-storage-\(UUID())", directoryHint: .isDirectory)
        let widgetDir = FileManager.default.temporaryDirectory
            .appending(path: "now-screen-widgets-\(UUID())", directoryHint: .isDirectory)
        let suiteName = "tuit.nowscreen.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NowScreenTransport.self]
        let urlSession = URLSession(configuration: config)
        let widgetStore = WidgetSnapshotStore(directory: widgetDir)
        let session = Session(
            storageDirectory: storageDir,
            userDefaults: defaults,
            urlSession: urlSession,
            widgetSnapshotStore: widgetStore,
            initialCredentials: .debug("now-screen-test-token")
        )
        session.serverURL = server
        return Fixture(
            storageDir: storageDir,
            widgetDir: widgetDir,
            suiteName: suiteName,
            session: session,
            widgetStore: widgetStore,
            navigation: AppNavigation(),
            model: NowScreenModel()
        )
    }

    private func makeTask(id: String, title: String, area: String?) -> TaskItem {
        TaskItem(
            id: id,
            title: title,
            brief: "",
            nextAction: "",
            doneMeans: "",
            owner: "alex",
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
            area: area,
            requires: [],
            prefers: [],
            recurrence: nil,
            attachments: [],
            openParts: nil,
            lastDoneAt: nil,
            lastSkipAt: nil,
            claim: nil,
            revision: 1,
            createdAt: "2026-10-01T00:00:00Z",
            updatedAt: "2026-10-01T00:00:00Z",
            createdBy: Author(user: "alex", agent: nil)
        )
    }

    private func makeNow(
        area: String?,
        areas: [String] = ["a", "b", "c"],
        taskIDs: [String],
        moreCount: Int = 0
    ) -> NowView {
        let also = taskIDs.map { id in
            QueueItem(
                task: makeTask(id: id, title: "Task \(id)", area: area),
                why: "",
                label: "",
                urgent: false,
                stale: false,
                snoozedUntil: nil,
                pinned: false
            )
        }
        return NowView(
            date: "2026-10-01",
            area: area,
            areas: areas,
            plan: [],
            newItems: [],
            also: also,
            moreCount: moreCount,
            urgent: [],
            enoughUntil: nil,
            waitingCount: 0,
            restingCount: 0,
            away: nil
        )
    }

    private func encodeNow(_ now: NowView) throws -> Data {
        try API.encoder.encode(now)
    }

    private func encodeTaskView(id: String, title: String, area: String?) throws -> Data {
        let view = TaskView(
            task: makeTask(id: id, title: title, area: area),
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
            )
        )
        return try API.encoder.encode(view)
    }

    nonisolated private static func queryParam(_ name: String, in request: URLRequest) -> String? {
        guard let url = request.url,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        return comps.queryItems?.first(where: { $0.name == name })?.value
    }

    nonisolated private static func requestBody(_ req: URLRequest) -> Data? {
        if let body = req.httpBody { return body }
        guard let stream = req.httpBodyStream else { return nil }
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

    @Test func staleSuccessAfterSwitchingAreasDoesNotOverwriteDisplayPublishErrorLoadingOrCaptureTarget() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedA = makeNow(area: "a", taskIDs: ["cached-a"])
        let cachedB = makeNow(area: "b", taskIDs: ["cached-b"])
        let freshA = makeNow(area: "a", taskIDs: ["fresh-a"])
        let freshB = makeNow(area: "b", taskIDs: ["fresh-b"])

        try f.store.save(encodeNow(cachedA), path: "/now", query: ["area": "a"])
        try f.store.save(encodeNow(cachedB), path: "/now", query: ["area": "b"])

        let gateA = HeldRequestGate()
        let freshBData = try encodeNow(freshB)
        let capturedTaskData = try encodeTaskView(id: "cap-1", title: "Follow up", area: "b")
        let capturedTitles = LockedArray<String>()

        NowScreenTransport.setHandler { req in
            if req.url?.path == "/api/tasks", req.httpMethod == "POST" {
                if let body = Self.requestBody(req),
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let title = json["title"] as? String {
                    capturedTitles.append(title)
                }
                return (201, capturedTaskData)
            }
            if Self.queryParam("area", in: req) == "a" {
                return try await gateA.handle(req)
            }
            if Self.queryParam("area", in: req) == "b" {
                return (200, freshBData)
            }
            return (404, Data(#"{"error":"not_found","message":"Unexpected route"}"#.utf8))
        }

        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        let loadA = Task { @MainActor in
            await f.model.load(session: f.session)
        }

        _ = await gateA.waitUntilArrived()
        #expect(f.model.busy)
        #expect(f.model.now?.also.map(\.id) == ["cached-a"])

        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)

        #expect(f.model.area == "b")
        #expect(f.navigation.nowArea == "b")
        #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.model.error == nil)
        #expect(!f.model.busy)
        #expect(f.widgetStore.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.widgetStore.load(area: "a") == nil)

        gateA.resume(status: 200, data: try encodeNow(freshA))
        await loadA.value

        #expect(f.model.area == "b")
        #expect(f.navigation.nowArea == "b")
        #expect(f.model.now?.area == "b")
        #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.model.error == nil)
        #expect(!f.model.busy)
        #expect(f.widgetStore.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.widgetStore.load(area: "a") == nil)

        let capture1 = await CaptureField.submit(
            rawText: "Follow up",
            area: f.model.area,
            session: f.session
        )
        #expect(capture1.sent)
        #expect(capture1.error == nil)

        let capture2 = await CaptureField.submit(
            rawText: "Explicit override #home",
            area: f.model.area,
            session: f.session
        )
        #expect(capture2.sent)
        #expect(capture2.error == nil)
        #expect(capturedTitles.values == ["Follow up #b", "Explicit override #home"])
        #expect(CaptureField.resolvedTitle(for: "Untagged item", area: "none") == "Untagged item")
    }

    @Test func staleUnfilteredLoadCannotOverwriteSelectedAreaOrPublishToWidgets() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedAll = makeNow(area: nil, taskIDs: ["cached-all"])
        let cachedB = makeNow(area: "b", taskIDs: ["cached-b"])
        let freshAll = makeNow(area: nil, taskIDs: ["fresh-all"])
        let freshB = makeNow(area: "b", taskIDs: ["fresh-b"])

        try f.store.save(encodeNow(cachedAll), path: "/now", query: [:])
        try f.store.save(encodeNow(cachedB), path: "/now", query: ["area": "b"])

        let gateAll = HeldRequestGate()
        let freshBData = try encodeNow(freshB)

        NowScreenTransport.setHandler { req in
            if Self.queryParam("area", in: req) == nil {
                return try await gateAll.handle(req)
            }
            return (200, freshBData)
        }

        let loadAll = Task { @MainActor in
            await f.model.load(session: f.session)
        }

        _ = await gateAll.waitUntilArrived()
        #expect(f.model.now?.also.map(\.id) == ["cached-all"])

        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)

        gateAll.resume(status: 200, data: try encodeNow(freshAll))
        await loadAll.value

        #expect(f.model.area == "b")
        #expect(f.model.now?.area == "b")
        #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.widgetStore.load(area: nil) == nil)
        #expect(f.widgetStore.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
    }

    @Test func staleServerAndAuthFailuresDoNotSurfaceErrorSignOutOrOverwriteB() async throws {
        for status in [500, 401] {
            let f = makeFixture()
            defer { f.cleanup() }

            let cachedA = makeNow(area: "a", taskIDs: ["cached-a"])
            let cachedB = makeNow(area: "b", taskIDs: ["cached-b"])
            let freshB = makeNow(area: "b", taskIDs: ["fresh-b"])

            try f.store.save(encodeNow(cachedA), path: "/now", query: ["area": "a"])
            try f.store.save(encodeNow(cachedB), path: "/now", query: ["area": "b"])

            let gateA = HeldRequestGate()
            let freshBData = try encodeNow(freshB)

            NowScreenTransport.setHandler { req in
                if Self.queryParam("area", in: req) == "a" {
                    return try await gateA.handle(req)
                }
                return (200, freshBData)
            }

            #expect(f.session.isSignedIn)
            #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
            let loadA = Task { @MainActor in
                await f.model.load(session: f.session)
            }

            _ = await gateA.waitUntilArrived()
            #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
            await f.model.load(session: f.session)

            let body = Data(#"{"error":"failed","message":"Stale A failure"}"#.utf8)
            gateA.resume(status: status, data: body)
            await loadA.value

            #expect(f.session.isSignedIn)
            #expect(f.model.area == "b")
            #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
            #expect(f.model.error == nil)
            #expect(!f.model.busy)
            #expect(f.session.error == nil)
            #expect(f.widgetStore.load(area: "a") == nil)
            #expect(f.widgetStore.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
            #expect(CaptureField.resolvedTitle(for: "Still in B", area: f.model.area) == "Still in B #b")
        }
    }

    @Test func staleTransportFailureDoesNotAffectSelectedAreaOfflineFlagOrLoadingState() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedB = makeNow(area: "b", taskIDs: ["cached-b"])
        let freshB = makeNow(area: "b", taskIDs: ["fresh-b"])
        try f.store.save(encodeNow(cachedB), path: "/now", query: ["area": "b"])

        let gateA = HeldRequestGate()
        let gateC = HeldRequestGate()
        let freshBData = try encodeNow(freshB)
        let freshCData = try encodeNow(makeNow(area: "c", taskIDs: ["fresh-c"]))

        NowScreenTransport.setHandler { req in
            switch Self.queryParam("area", in: req) {
            case "a": return try await gateA.handle(req)
            case "b": return (200, freshBData)
            case "c": return try await gateC.handle(req)
            default: return (404, Data())
            }
        }

        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        let loadA = Task { @MainActor in
            await f.model.load(session: f.session)
        }
        _ = await gateA.waitUntilArrived()

        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)
        #expect(!f.model.busy)
        #expect(!f.store.offline)

        // Start C and keep it in flight while stale A fails with a transport error.
        #expect(f.model.selectArea("c", session: f.session, navigation: f.navigation))
        let loadC = Task { @MainActor in
            await f.model.load(session: f.session)
        }
        _ = await gateC.waitUntilArrived()
        #expect(f.model.busy)

        gateA.resume(throwing: URLError(.timedOut))
        await loadA.value

        #expect(!f.store.offline)
        #expect(f.model.area == "c")
        #expect(f.model.busy)
        #expect(f.model.error == nil)
        #expect(f.widgetStore.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])

        gateC.resume(status: 200, data: freshCData)
        await loadC.value

        #expect(!f.model.busy)
        #expect(f.model.now?.also.map(\.id) == ["fresh-c"])
        #expect(f.widgetStore.load(area: "c")?.now?.also.map(\.id) == ["fresh-c"])
    }

    @Test func staleSuccessDoesNotClearCurrentLoadsError() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedA = makeNow(area: "a", taskIDs: ["cached-a"])
        let cachedB = makeNow(area: "b", taskIDs: ["cached-b"])
        let freshA = makeNow(area: "a", taskIDs: ["fresh-a"])
        try f.store.save(encodeNow(cachedA), path: "/now", query: ["area": "a"])
        try f.store.save(encodeNow(cachedB), path: "/now", query: ["area": "b"])

        let gateA = HeldRequestGate()
        NowScreenTransport.setHandler { req in
            if Self.queryParam("area", in: req) == "a" {
                return try await gateA.handle(req)
            }
            return (500, Data(#"{"error":"boom","message":"Area B unavailable"}"#.utf8))
        }

        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        let loadA = Task { @MainActor in
            await f.model.load(session: f.session)
        }
        _ = await gateA.waitUntilArrived()

        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)
        #expect(f.model.error == "Area B unavailable")
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(!f.model.busy)

        gateA.resume(status: 200, data: try encodeNow(freshA))
        await loadA.value

        #expect(f.model.area == "b")
        #expect(f.model.error == "Area B unavailable")
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(f.widgetStore.load(area: "a") == nil)
        #expect(f.widgetStore.load(area: "b") == nil)
    }

    @Test func preservesOfflineFallbackForCachedAndUncachedAreas() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedA = makeNow(area: "a", taskIDs: ["cached-a"])
        let cachedB = makeNow(area: "b", taskIDs: ["cached-b"])
        try f.store.save(encodeNow(cachedA), path: "/now", query: ["area": "a"])
        try f.store.save(encodeNow(cachedB), path: "/now", query: ["area": "b"])

        NowScreenTransport.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }

        // Going offline on B falls back to cached B and marks the store offline.
        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)
        #expect(f.store.offline)
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(f.model.error == nil)

        // Switching to uncached C while offline stays on B and reports the offline message.
        #expect(!f.model.selectArea("c", session: f.session, navigation: f.navigation))
        #expect(f.model.area == "b")
        #expect(f.navigation.nowArea == "b")
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(f.model.error == "This area's Now view hasn't been saved yet. Use Tasks to browse saved tasks offline.")

        // Switching to cached A while offline succeeds from the saved snapshot.
        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)
        #expect(f.model.area == "a")
        #expect(f.model.now?.also.map(\.id) == ["cached-a"])
        #expect(f.model.error == nil)
        #expect(CaptureField.resolvedTitle(for: "Offline item", area: f.model.area) == "Offline item #a")
    }

    @Test func preservesPaginationAndIgnoresStaleExpandedPageOnAreaSwitch() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let page1A = makeNow(area: "a", taskIDs: ["a-1"], moreCount: 1)
        let page2A = makeNow(area: "a", taskIDs: ["a-1", "a-2"], moreCount: 0)
        let page1B = makeNow(area: "b", taskIDs: ["b-1"], moreCount: 0)

        try f.store.save(encodeNow(page1A), path: "/now", query: ["area": "a"])
        try f.store.save(encodeNow(page1B), path: "/now", query: ["area": "b"])

        let gateAExpanded = HeldRequestGate()
        let page1AData = try encodeNow(page1A)
        let page1BData = try encodeNow(page1B)
        let recordedQueries = LockedArray<(area: String?, limit: String?)>()

        NowScreenTransport.setHandler { req in
            let area = Self.queryParam("area", in: req)
            let limit = Self.queryParam("limit", in: req)
            recordedQueries.append((area, limit))
            if area == "a", limit != nil {
                return try await gateAExpanded.handle(req)
            }
            if area == "a" {
                return (200, page1AData)
            }
            return (200, page1BData)
        }

        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)
        #expect(f.model.limit == NowScreen.pageSize)
        #expect(recordedQueries.values.last?.limit == nil)

        let loadExpandedA = Task { @MainActor in
            await f.model.more(session: f.session)
        }

        let expandedReq = await gateAExpanded.waitUntilArrived()
        #expect(f.model.limit == NowScreen.pageSize * 2)
        #expect(Self.queryParam("limit", in: expandedReq) == String(NowScreen.pageSize * 2))
        // Keep the shown list intact while reloading expanded pages.
        #expect(f.model.now?.also.map(\.id) == ["a-1"])

        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        #expect(f.model.limit == NowScreen.pageSize)
        await f.model.load(session: f.session)
        #expect(recordedQueries.values.last?.area == "b")
        #expect(recordedQueries.values.last?.limit == nil)
        #expect(f.model.now?.also.map(\.id) == ["b-1"])

        gateAExpanded.resume(status: 200, data: try encodeNow(page2A))
        await loadExpandedA.value

        #expect(f.model.area == "b")
        #expect(f.model.limit == NowScreen.pageSize)
        #expect(f.model.now?.also.map(\.id) == ["b-1"])
        #expect(f.widgetStore.load(area: "b")?.now?.also.map(\.id) == ["b-1"])
    }

    @Test func offlineLinkedAreaOnAppearPreservesCachedResultsAndShowsError() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedAll = makeNow(area: nil, taskIDs: ["cached-all"])
        let cachedA = makeNow(area: "a", taskIDs: ["cached-a"])
        try f.store.save(encodeNow(cachedAll), path: "/now", query: [:])
        try f.store.save(encodeNow(cachedA), path: "/now", query: ["area": "a"])
        f.store.setOffline(true)

        // Initial appear with an uncached linked area offline falls back to cached All while keeping the error.
        f.navigation.nowArea = "uncached"
        await f.model.appear(session: f.session, navigation: f.navigation)
        #expect(f.model.area == nil)
        #expect(f.navigation.nowArea == nil)
        #expect(f.model.now?.also.map(\.id) == ["cached-all"])
        #expect(f.model.error == "This area's Now view hasn't been saved yet. Use Tasks to browse saved tasks offline.")

        // Switching to cached A and then reappearing with an uncached linked area keeps A displayed and error visible.
        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        await f.model.load(session: f.session)
        #expect(f.model.now?.also.map(\.id) == ["cached-a"])
        #expect(f.model.error == nil)

        f.navigation.nowArea = "uncached"
        await f.model.appear(session: f.session, navigation: f.navigation)
        #expect(f.model.area == "a")
        #expect(f.navigation.nowArea == "a")
        #expect(f.model.now?.also.map(\.id) == ["cached-a"])
        #expect(f.model.error == "This area's Now view hasn't been saved yet. Use Tasks to browse saved tasks offline.")
    }

    @Test func captureSubmitRunsCallbacksOnceInOrderOnImmediateAndQueuedSuccessAndNeverOnFailure() async throws {
        let f = makeFixture()
        defer { f.cleanup() }

        let cachedA = makeNow(area: "a", taskIDs: ["cached-a"])
        try f.store.save(encodeNow(cachedA), path: "/now", query: ["area": "a"])

        let sentTitles = LockedArray<String>()
        let createdData = try encodeTaskView(id: "cap-ok", title: "Immediate item", area: "b")

        NowScreenTransport.setHandler { req in
            if req.url?.path == "/api/tasks", req.httpMethod == "POST" {
                if let body = Self.requestBody(req),
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let title = json["title"] as? String {
                    sentTitles.append(title)
                }
                return (201, createdData)
            }
            return (404, Data())
        }

        // Normal online success: tags selected area #b and runs onAccepted then onAdded once.
        #expect(f.model.selectArea("b", session: f.session, navigation: f.navigation))
        var events: [String] = []
        let normal = await CaptureField.submit(
            rawText: "Immediate item",
            area: f.model.area,
            session: f.session,
            onAccepted: { events.append("accepted") },
            onAdded: { events.append("added") }
        )
        #expect(normal.sent)
        #expect(normal.error == nil)
        #expect(events == ["accepted", "added"])
        #expect(sentTitles.values == ["Immediate item #b"])

        // Queued offline save: tags selected area #a and runs onAccepted then onAdded once.
        f.store.setOffline(true)
        #expect(f.model.selectArea("a", session: f.session, navigation: f.navigation))
        events.removeAll()
        let queued = await CaptureField.submit(
            rawText: "Queued item",
            area: f.model.area,
            session: f.session,
            onAccepted: { events.append("accepted") },
            onAdded: { events.append("added") }
        )
        #expect(queued.sent)
        #expect(queued.error == nil)
        #expect(events == ["accepted", "added"])
        #expect(f.store.pending.count == 1)
        #expect(f.store.pending.first?.json["title"] as? String == "Queued item #a")

        // Failure (server error and blank input): never runs callbacks.
        f.store.setOffline(false)
        NowScreenTransport.setHandler { _ in
            (400, Data(#"{"error":"invalid","message":"Title rejected"}"#.utf8))
        }
        events.removeAll()
        let failed = await CaptureField.submit(
            rawText: "Rejected item",
            area: f.model.area,
            session: f.session,
            onAccepted: { events.append("accepted") },
            onAdded: { events.append("added") }
        )
        #expect(!failed.sent)
        #expect(failed.error == "Title rejected")
        #expect(events.isEmpty)

        let blank = await CaptureField.submit(
            rawText: "  \n ",
            area: f.model.area,
            session: f.session,
            onAccepted: { events.append("accepted") },
            onAdded: { events.append("added") }
        )
        #expect(!blank.sent)
        #expect(blank.error == nil)
        #expect(events.isEmpty)
    }
}
