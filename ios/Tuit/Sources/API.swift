import Foundation

enum APIError: LocalizedError {
    /// The token was revoked or has expired: the app must sign in again.
    case unauthenticated
    case queued
    /// This change and someone else's overlap. It is kept, and the task's screen asks which wins.
    case needsChoice(String)
    /// Someone else changed the task first (HTTP 409). The caller reloads and shows the message.
    /// `current` is the task as the server has it now.
    case conflict(String, current: TaskItem? = nil)
    /// HTTP 403 (access was refused or withdrawn).
    case forbidden(String)
    /// HTTP 404 (a task is gone/hidden, or an older server lacks a newer endpoint).
    case notFound(String)
    case server(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .queued: "Saved on this phone. Waiting to sync."
        case .unauthenticated: "You've been signed out. Sign in again."
        case .needsChoice(let m): m
        case .conflict(let m, _): "Someone changed this first. \(m)"
        case .forbidden(let m): m
        case .notFound(let m): m
        case .server(let m): m
        case .transport(let m): m
        }
    }
}

/// A thin client for the REST API. Every rule (urgency, recurrence, visibility) is the
/// server's; this only moves JSON.
struct API {
    let base: URL
    let credentials: Credentials
    var offlineStore: OfflineStore? = nil
    var urlSession: URLSession = .shared

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    func get<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        try await send("GET", path, query: query, body: nil as [String: String]?)
    }

    func post<T: Decodable, B: Encodable>(_ path: String, _ body: B) async throws -> T {
        try await send("POST", path, body: body)
    }

    func patch<T: Decodable, B: Encodable>(_ path: String, _ body: B) async throws -> T {
        try await send("PATCH", path, body: body)
    }

    func delete<T: Decodable, B: Encodable>(_ path: String, _ body: B) async throws -> T {
        try await send("DELETE", path, body: body)
    }

    private func send<T: Decodable, B: Encodable>(
        _ method: String, _ path: String, query: [String: String] = [:], body: B?
    ) async throws -> T {
        let encoded = try body.map { try Self.encoder.encode($0) }
        if method != "GET", let store = offlineStore, let encoded,
           Self.canQueue(method, path, encoded) {
            let item = try store.enqueue(method: method, path: path, body: encoded)
            if !store.offline { try await sync() }
            if let pending = store.pending.first(where: { $0.id == item.id }) {
                if let problem = pending.problem {
                    if pending.conflict != nil { throw APIError.needsChoice(problem) }
                    // Refused while the person is still here to fix it: the form keeps their text.
                    let rejectedError = store.takeRejectedError(item.id)
                    if pending.rejected == true { try store.remove(item.id) }
                    throw rejectedError ?? APIError.server(problem)
                }
                throw APIError.queued
            }
            guard let result = store.takeResponse(item.id) else { throw CancellationError() }
            return try Self.decoder.decode(T.self, from: result)
        }
        // Only after queueing: the store needs the stand-in id to know which revision it stood for.
        let path = offlineStore?.resolve(path: path) ?? path
        // A capture that hasn't synced has no page on the server to ask for.
        let unsynced = path.hasPrefix("/tasks/" + PendingChange.localPrefix)
        if method == "GET", path != "/changes", offlineStore?.offline == true || unsynced {
            guard let data = offlineStore?.cached(path, query: query) else {
                throw APIError.transport("This view hasn't been saved on this phone yet. Connect to load it.")
            }
            return try Self.decoder.decode(T.self, from: data)
        }
        let reachabilityGeneration = offlineStore?.reachabilityGeneration
        do {
            let data = try await request(method, path, query: query, body: encoded)
            let value = try Self.decoder.decode(T.self, from: data)
            offlineStore?.setOffline(false)
            guard method == "GET", path != "/changes", let store = offlineStore else { return value }
            try? store.save(data, path: path, query: query)
            return try Self.decoder.decode(T.self, from: store.overlaid(data, path: path, query: query))
        } catch APIError.transport(let message) {
            if offlineStore?.reachabilityGeneration == reachabilityGeneration {
                offlineStore?.setOffline(true)
            }
            if method != "GET" { throw APIError.transport(message) }
            if method == "GET", let data = offlineStore?.cached(path, query: query) {
                return try Self.decoder.decode(T.self, from: data)
            }
            throw APIError.transport("No connection, and this view hasn't been saved on this phone yet.")
        }
    }

    static func canQueue(_ method: String, _ path: String, _ body: Data) -> Bool {
        guard path == "/tasks" || path.hasPrefix("/tasks/"),
              let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return false }
        // Snooze and pin set a value rather than add to the history, so sending one twice is harmless.
        return json["idempotency_key"] is String || path.hasSuffix("/snooze") || path.hasSuffix("/pin")
    }

    func sync() async throws {
        guard let store = offlineStore else { return }
        try await store.sync { item in
            try await request(item.method, item.path, body: item.body, asOf: item.savedAt)
        }
    }

    private func request(
        _ method: String, _ path: String, query: [String: String] = [:], body: Data?, asOf: Date? = nil
    ) async throws -> Data {
        do {
            return try await attempt(
                method, path, query: query, body: body, asOf: asOf,
                token: credentials.accessToken(urlSession: urlSession)
            )
        } catch APIError.unauthenticated where credentials.canRefresh {
            let fresh = try await credentials.accessToken(forceRefresh: true, urlSession: urlSession)
            return try await attempt(method, path, query: query, body: body, asOf: asOf, token: fresh)
        }
    }

    private func attempt(
        _ method: String, _ path: String, query: [String: String], body: Data?, asOf: Date?, token: String
    ) async throws -> Data {
        var comps = URLComponents(url: base.appending(path: "api" + path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // "Tomorrow" means the day after it was tapped, however long the change waited to sync.
        if let asOf { req.setValue(ISO8601DateFormatter().string(from: asOf), forHTTPHeaderField: "Tuit-As-Of") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: req)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw APIError.transport("Couldn't reach Tuit. \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if status == 401 { throw APIError.unauthenticated }
            // Down for a moment (a deploy, a busy gateway), which says nothing about the request.
            if [408, 429, 502, 503, 504].contains(status) {
                throw APIError.transport("Tuit isn't answering right now (HTTP \(status)).")
            }
            if status == 403 { try offlineStore?.invalidateSnapshots() }
            let parts = path.split(separator: "/")
            if status == 404, method == "GET", parts.count == 2, parts[0] == "tasks" {
                try offlineStore?.forget(taskID: String(parts[1]))
            }
            let message = (try? Self.decoder.decode(APIErrorBody.self, from: data))?.message
                ?? "Tuit said no (HTTP \(status))."
            if status == 403 { throw APIError.forbidden(message) }
            if status == 409 {
                throw APIError.conflict(message, current: (try? Self.decoder.decode(ConflictBody.self, from: data))?.current)
            }
            if status == 404 { throw APIError.notFound(message) }
            throw APIError.server(message)
        }
        return data
    }
}

private struct ConflictBody: Decodable {
    var current: TaskItem
}

/// Request bodies. Optional fields left nil are omitted, so the server leaves them alone.
struct CaptureBody: Encodable {
    var title: String
    var parentId: String? = nil
    var idempotencyKey = UUID().uuidString
}

struct CheckpointBody: Encodable {
    var note: String
    var kind: String? = nil
    var brief: String? = nil
    var nextAction: String? = nil
    var nextActor: String? = nil
    var state: String? = nil
    var waiting: WaitingBody? = nil
    var expectedRevision: Int? = nil
    var idempotencyKey = UUID().uuidString
}

struct WaitingBody: Encodable {
    var kind: String
    var `for`: String? = nil
    var followUp: String? = nil
}

struct HandoffBody: Encodable {
    var to: String
    var note: String? = nil
    var nextAction: String? = nil
    var expectedRevision: Int? = nil
    var idempotencyKey = UUID().uuidString
}

struct AskQuestionBody: Encodable {
    var to: String
    var prompt: String
    var options: [String]
    var note: String? = nil
    var expectedRevision: Int? = nil
    var idempotencyKey = UUID().uuidString
}

struct AnswerQuestionBody: Encodable {
    var answer: String
    var note: String? = nil
    var expectedRevision: Int? = nil
    var idempotencyKey = UUID().uuidString
}

struct CompleteBody: Encodable {
    // Keep when you did it, even if delivery waits until after a flight.
    var at: String? = ISO8601DateFormatter().string(from: .now)
    var note: String? = nil
    var expectedRevision: Int? = nil
    /// What happens to open parts: "done", "expire" or "detach". Required when there are any.
    var openParts: String? = nil
    var idempotencyKey = UUID().uuidString
}

struct CloseBody: Encodable {
    var state: String
    var reason: String? = nil
    var expectedRevision: Int? = nil
    var openParts: String? = nil
    var idempotencyKey = UUID().uuidString
}

struct RevisionBody: Encodable {
    var expectedRevision: Int? = nil
    var idempotencyKey = UUID().uuidString
}

struct SnoozeBody: Encodable {
    var until: String?

    // `until: null` un-snoozes, so it must be sent rather than omitted.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(until, forKey: .until)
    }

    private enum CodingKeys: String, CodingKey { case until }
}

struct PinBody: Encodable {
    var pinned: Bool
}

struct EnoughBody: Encodable {
    var on: Bool
}

struct SetAreaBody: Encodable {
    var hiddenByDefault: Bool?
    var scope: String? = nil

    // `hidden_by_default: null` clears a personal override back to the area default, so encode nil explicitly.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hiddenByDefault, forKey: .hiddenByDefault)
        try c.encodeIfPresent(scope, forKey: .scope)
    }

    private enum CodingKeys: String, CodingKey { case hiddenByDefault, scope }
}

struct AttachBody: Encodable {
    var url: String
    var title: String? = nil
    var expectedRevision: Int? = nil
    var idempotencyKey = UUID().uuidString
}

struct Empty: Encodable {}

/// A PATCH that sends only what changed. Moments go as text the server parses ("fri",
/// "2026-10-03"); an empty string clears the field, sent as null.
struct EditBody: Encodable {
    var title: String?
    var brief: String?
    var nextAction: String?
    var doneMeans: String?
    var visibility: String?
    var area: String?
    var target: String?
    var deadline: String?
    var availableFrom: String?
    var expires: String?
    var expectedRevision: Int?
    var idempotencyKey = UUID().uuidString

    private enum CodingKeys: String, CodingKey {
        case title, brief, nextAction, doneMeans, visibility, area
        case target, deadline, availableFrom, expires, expectedRevision, idempotencyKey
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(brief, forKey: .brief)
        try c.encodeIfPresent(nextAction, forKey: .nextAction)
        try c.encodeIfPresent(doneMeans, forKey: .doneMeans)
        try c.encodeIfPresent(visibility, forKey: .visibility)
        try c.encodeIfPresent(area, forKey: .area)
        for (key, value) in [
            (CodingKeys.target, target), (.deadline, deadline),
            (.availableFrom, availableFrom), (.expires, expires),
        ] {
            guard let value else { continue }
            if value.isEmpty { try c.encodeNil(forKey: key) } else { try c.encode(value, forKey: key) }
        }
        try c.encodeIfPresent(expectedRevision, forKey: .expectedRevision)
        try c.encode(idempotencyKey, forKey: .idempotencyKey)
    }
}
