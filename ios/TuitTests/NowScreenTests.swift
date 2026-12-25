import Foundation
import Testing
@testable import Tuit

nonisolated private final class NowScreenTransport: URLProtocol, @unchecked Sendable {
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

nonisolated private final class HeldRequestGate: @unchecked Sendable {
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
        let store: OfflineStore
        let api: API
        let session: Session
        let navigation: AppNavigation
        let model: NowScreenModel

        func cleanup() {
            NowScreenTransport.setHandler(nil)
            store.clear()
            WidgetSnapshotStore.shared.clearAll()
            Credentials.clear()
        }
    }

    private func makeFixture(server: String = "https://now-screen-tests.example") -> Fixture {
        WidgetSnapshotStore.shared.clearAll()
        let store = OfflineStore(
            server: server,
            file: FileManager.default.temporaryDirectory.appending(path: "\(UUID())/offline.json")
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NowScreenTransport.self]
        let api = API(
            base: URL(string: server)!,
            credentials: .debug("now-screen-test-token"),
            offlineStore: store,
            urlSession: URLSession(configuration: config)
        )
        let session = Session()
        session.serverURL = server
        return Fixture(
            store: store,
            api: api,
            session: session,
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

        var published: [NowView] = []
        let publish: (NowView) -> Void = { now in
            published.append(now)
            f.session.publishNow(now)
        }

        #expect(f.model.selectArea("a", offlineStore: f.store, navigation: f.navigation))
        let loadA = Task { @MainActor in
            await f.model.load(
                api: f.api,
                offlineStore: f.store,
                publishNow: publish,
                handleError: { f.session.handle($0) }
            )
        }

        _ = await gateA.waitUntilArrived()
        #expect(f.model.busy)
        #expect(f.model.now?.also.map(\.id) == ["cached-a"])

        #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: publish,
            handleError: { f.session.handle($0) }
        )

        #expect(f.model.area == "b")
        #expect(f.navigation.nowArea == "b")
        #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.model.error == nil)
        #expect(!f.model.busy)
        #expect(published.map(\.area) == ["b"])
        #expect(WidgetSnapshotStore.shared.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
        #expect(WidgetSnapshotStore.shared.load(area: "a") == nil)

        gateA.resume(status: 200, data: try encodeNow(freshA))
        await loadA.value

        #expect(f.model.area == "b")
        #expect(f.navigation.nowArea == "b")
        #expect(f.model.now?.area == "b")
        #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
        #expect(f.model.error == nil)
        #expect(!f.model.busy)
        #expect(published.map(\.area) == ["b"])
        #expect(WidgetSnapshotStore.shared.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
        #expect(WidgetSnapshotStore.shared.load(area: "a") == nil)

        let capture1 = await CaptureField.submit(
            rawText: "Follow up",
            area: f.model.area,
            api: f.api,
            handleError: { f.session.handle($0) }
        )
        #expect(capture1.sent)
        #expect(capture1.error == nil)

        let capture2 = await CaptureField.submit(
            rawText: "Explicit override #home",
            area: f.model.area,
            api: f.api,
            handleError: { f.session.handle($0) }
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

        var published: [NowView] = []
        let publish: (NowView) -> Void = { now in
            published.append(now)
            f.session.publishNow(now)
        }

        let loadAll = Task { @MainActor in
            await f.model.load(
                api: f.api,
                offlineStore: f.store,
                publishNow: publish,
                handleError: { f.session.handle($0) }
            )
        }

        _ = await gateAll.waitUntilArrived()
        #expect(f.model.now?.also.map(\.id) == ["cached-all"])

        #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: publish,
            handleError: { f.session.handle($0) }
        )

        gateAll.resume(status: 200, data: try encodeNow(freshAll))
        await loadAll.value

        #expect(f.model.area == "b")
        #expect(f.model.now?.area == "b")
        #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
        #expect(published.map(\.area) == ["b"])
        #expect(WidgetSnapshotStore.shared.load(area: nil) == nil)
        #expect(WidgetSnapshotStore.shared.load(area: "b")?.now?.also.map(\.id) == ["fresh-b"])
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

            var published: [NowView] = []
            var handledErrors: [String] = []

            #expect(f.model.selectArea("a", offlineStore: f.store, navigation: f.navigation))
            let loadA = Task { @MainActor in
                await f.model.load(
                    api: f.api,
                    offlineStore: f.store,
                    publishNow: { published.append($0); f.session.publishNow($0) },
                    handleError: {
                        let msg = f.session.handle($0)
                        handledErrors.append(msg)
                        return msg
                    }
                )
            }

            _ = await gateA.waitUntilArrived()
            #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
            await f.model.load(
                api: f.api,
                offlineStore: f.store,
                publishNow: { published.append($0); f.session.publishNow($0) },
                handleError: {
                    let msg = f.session.handle($0)
                    handledErrors.append(msg)
                    return msg
                }
            )

            let body = Data(#"{"error":"failed","message":"Stale A failure"}"#.utf8)
            gateA.resume(status: status, data: body)
            await loadA.value

            #expect(f.model.area == "b")
            #expect(f.model.now?.also.map(\.id) == ["fresh-b"])
            #expect(f.model.error == nil)
            #expect(!f.model.busy)
            #expect(handledErrors.isEmpty)
            #expect(f.session.error == nil)
            #expect(published.map(\.area) == ["b"])
            #expect(WidgetSnapshotStore.shared.load(area: "a") == nil)
            #expect(CaptureField.resolvedTitle(for: "Still in B", area: f.model.area) == "Still in B #b")
        }
    }

    @Test func staleTransportFailureDoesNotAffectSelectedAreaOrLoadingState() async throws {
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

        var published: [NowView] = []
        let publish: (NowView) -> Void = { published.append($0); f.session.publishNow($0) }

        #expect(f.model.selectArea("a", offlineStore: f.store, navigation: f.navigation))
        let loadA = Task { @MainActor in
            await f.model.load(
                api: f.api,
                offlineStore: f.store,
                publishNow: publish,
                handleError: { f.session.handle($0) }
            )
        }
        _ = await gateA.waitUntilArrived()

        #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: publish,
            handleError: { f.session.handle($0) }
        )
        #expect(!f.model.busy)

        // Start C and keep it in flight while stale A fails with a transport error.
        #expect(f.model.selectArea("c", offlineStore: f.store, navigation: f.navigation))
        let loadC = Task { @MainActor in
            await f.model.load(
                api: f.api,
                offlineStore: f.store,
                publishNow: publish,
                handleError: { f.session.handle($0) }
            )
        }
        _ = await gateC.waitUntilArrived()
        #expect(f.model.busy)

        gateA.resume(throwing: URLError(.timedOut))
        await loadA.value

        #expect(f.model.area == "c")
        #expect(f.model.busy)
        #expect(f.model.error == nil)
        #expect(published.map(\.area) == ["b"])

        gateC.resume(status: 200, data: freshCData)
        await loadC.value

        #expect(!f.model.busy)
        #expect(f.model.now?.also.map(\.id) == ["fresh-c"])
        #expect(published.map(\.area) == ["b", "c"])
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

        var published: [NowView] = []
        let publish: (NowView) -> Void = { published.append($0); f.session.publishNow($0) }

        #expect(f.model.selectArea("a", offlineStore: f.store, navigation: f.navigation))
        let loadA = Task { @MainActor in
            await f.model.load(
                api: f.api,
                offlineStore: f.store,
                publishNow: publish,
                handleError: { f.session.handle($0) }
            )
        }
        _ = await gateA.waitUntilArrived()

        #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: publish,
            handleError: { f.session.handle($0) }
        )
        #expect(f.model.error == "Area B unavailable")
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(!f.model.busy)

        gateA.resume(status: 200, data: try encodeNow(freshA))
        await loadA.value

        #expect(f.model.area == "b")
        #expect(f.model.error == "Area B unavailable")
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(published.isEmpty)
        #expect(WidgetSnapshotStore.shared.load(area: "a") == nil)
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
        #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: { f.session.publishNow($0) },
            handleError: { f.session.handle($0) }
        )
        #expect(f.store.offline)
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(f.model.error == nil)

        // Switching to uncached C while offline stays on B and reports the offline message.
        #expect(!f.model.selectArea("c", offlineStore: f.store, navigation: f.navigation))
        #expect(f.model.area == "b")
        #expect(f.navigation.nowArea == "b")
        #expect(f.model.now?.also.map(\.id) == ["cached-b"])
        #expect(f.model.error == "This area's Now view hasn't been saved yet. Use Tasks to browse saved tasks offline.")

        // Switching to cached A while offline succeeds from the saved snapshot.
        #expect(f.model.selectArea("a", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: { f.session.publishNow($0) },
            handleError: { f.session.handle($0) }
        )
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

        #expect(f.model.selectArea("a", offlineStore: f.store, navigation: f.navigation))
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: { f.session.publishNow($0) },
            handleError: { f.session.handle($0) }
        )
        #expect(f.model.limit == NowScreen.pageSize)
        #expect(recordedQueries.values.last?.limit == nil)

        let loadExpandedA = Task { @MainActor in
            await f.model.more(
                api: f.api,
                offlineStore: f.store,
                publishNow: { f.session.publishNow($0) },
                handleError: { f.session.handle($0) }
            )
        }

        let expandedReq = await gateAExpanded.waitUntilArrived()
        #expect(f.model.limit == NowScreen.pageSize * 2)
        #expect(Self.queryParam("limit", in: expandedReq) == String(NowScreen.pageSize * 2))
        // Keep the shown list intact while reloading expanded pages.
        #expect(f.model.now?.also.map(\.id) == ["a-1"])

        #expect(f.model.selectArea("b", offlineStore: f.store, navigation: f.navigation))
        #expect(f.model.limit == NowScreen.pageSize)
        await f.model.load(
            api: f.api,
            offlineStore: f.store,
            publishNow: { f.session.publishNow($0) },
            handleError: { f.session.handle($0) }
        )
        #expect(recordedQueries.values.last?.area == "b")
        #expect(recordedQueries.values.last?.limit == nil)
        #expect(f.model.now?.also.map(\.id) == ["b-1"])

        gateAExpanded.resume(status: 200, data: try encodeNow(page2A))
        await loadExpandedA.value

        #expect(f.model.area == "b")
        #expect(f.model.limit == NowScreen.pageSize)
        #expect(f.model.now?.also.map(\.id) == ["b-1"])
    }
}
