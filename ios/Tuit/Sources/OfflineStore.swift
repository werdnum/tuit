import CryptoKit
import Foundation
import Observation

/// Durable snapshots and an ordered outbox for this sign-in. Never stores credentials.
/// Writes hit disk before the network; a lost response is retried with the same key/revision.
/// Snapshots hold what the server said; reads lay the waiting changes over them.
@Observable
final class OfflineStore {
    struct Snapshot: Codable {
        var data: Data
        var savedAt: Date
    }
    typealias Pending = PendingChange
    private struct State: Codable {
        var server: String
        var snapshots: [String: Snapshot] = [:]
        var pending: [Pending] = []
        // Optional, so files saved by an older build still decode.
        /// Where the change feed had been read to when the snapshots were last complete.
        var cursor: String?
        /// The server's ids for captures made here, by the stand-in ids screens may still hold.
        var captured: [String: Captured]?
        /// Verified personal account id (`me.user.id`) for isolating preserved edits on expiry.
        var userId: String?
    }
    struct Captured: Codable {
        var id: String
        var revision: Int
    }
    private struct PreservedOutbox: Codable {
        var server: String
        var userId: String
        var pending: [Pending]
        var captured: [String: Captured]?
    }

    private var state: State
    private let file: URL
    private var active = true
    private var unreadable = false
    private var responses: [String: Data] = [:]
    private var rejectedErrors: [String: APIError] = [:]
    private static var current: OfflineStore?

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Tuit", directoryHint: .isDirectory)
    }

    static func canonicalServer(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://\(s)" }
        while s.hasSuffix("/") { s.removeLast() }
        guard var comps = URLComponents(string: s), let host = comps.host?.lowercased() else {
            return s.lowercased()
        }
        comps.scheme = comps.scheme?.lowercased()
        comps.host = host
        if (comps.scheme == "https" && comps.port == 443) || (comps.scheme == "http" && comps.port == 80) {
            comps.port = nil
        }
        return comps.string ?? s
    }

    static func open(server: String, identity: String, in directory: URL = defaultDirectory) -> OfflineStore {
        let file = file(for: identity, in: directory)
        if let current, current.active,
           canonicalServer(current.state.server) == canonicalServer(server),
           current.file == file { return current }
        let store = OfflineStore(server: server, file: file)
        current = store
        return store
    }

    func takeResponse(_ id: String) -> Data? { responses.removeValue(forKey: id) }
    func takeRejectedError(_ id: String) -> APIError? { rejectedErrors.removeValue(forKey: id) }
    private(set) var offline = false
    private(set) var reachabilityGeneration: UInt64 = 0
    private(set) var syncing = false
    private(set) var storageError: String?
    /// Counts answers from the server about saved changes, so screens know to reload.
    private(set) var settled = 0
    var pending: [Pending] { state.pending }
    var cursor: String? { state.cursor }
    var conflicts: [Pending] { state.pending.filter { $0.problem != nil } }
    func pending(for taskID: String) -> [Pending] {
        let id = resolve(id: taskID)
        return state.pending.filter { $0.taskID == id }
    }
    var lastSaved: Date? { state.snapshots.values.map(\.savedAt).min() }

    init(server: String, file: URL) {
        self.file = file
        state = State(server: server)
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
                if Self.canonicalServer(saved.server) == Self.canonicalServer(server) { state = saved }
                else { try FileManager.default.removeItem(at: file) }
            } catch {
                // Keep the original file for recovery; never overwrite an unreadable outbox.
                unreadable = true
                storageError = "Saved data couldn't be read. Sign out to reset this phone's saved data."
            }
        }
    }

    static func file(for identity: String, in directory: URL = defaultDirectory) -> URL {
        directory.appending(path: "offline-\(identity).json")
    }

    static func preservedFile(server: String, userId: String, in directory: URL = defaultDirectory) -> URL {
        let canonical = canonicalServer(server)
        let digest = SHA256.hash(data: Data("\(canonical)\n\(userId)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appending(path: "pending-\(digest).json")
    }

    var knownUserId: String? { Self.verifiedUserId(in: state) }

    private static func verifiedUserId(in state: State) -> String? {
        if let uid = state.userId, !uid.isEmpty { return uid }
        guard let data = state.snapshots[key("/me")]?.data,
              let me = try? API.decoder.decode(Me.self, from: data),
              me.agent == nil,
              let uid = me.user?.id, !uid.isEmpty
        else { return nil }
        return uid
    }

    static func key(_ path: String, _ query: [String: String] = [:]) -> String {
        // Encode components so different queries cannot alias one another.
        let pairs = query.keys.sorted().map { [$0, query[$0]!] }
        let encoded = try! JSONEncoder().encode(pairs)
        return path + "?" + encoded.base64EncodedString()
    }

    /// What to show for this view: the last answer saved, with waiting changes applied.
    func cached(_ path: String, query: [String: String] = [:]) -> Data? {
        let path = resolve(path: path)
        if let capture = capture(at: path) { return try? API.encoder.encode(capture) }
        return saved(path, query: query).map { overlaid($0, path: path, query: query) }
    }

    private func saved(_ path: String, query: [String: String]) -> Data? {
        guard active else { return nil }
        if let snapshot = state.snapshots[Self.key(path, query)] { return snapshot.data }
        if path == "/tasks", let all = state.snapshots[Self.key("/tasks")],
           let list = try? API.decoder.decode(TaskList.self, from: all.data) {
            let tasks = filterOfflineTasks(list.tasks, state: query["state"], area: query["area"], text: query["q"])
            return try? API.encoder.encode(TaskList(tasks: tasks))
        }
        if path == "/browse", let all = state.snapshots[Self.key("/tasks")],
           let list = try? API.decoder.decode(TaskList.self, from: all.data) {
            let q = (query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let stateParam = query["state"].flatMap { $0.isEmpty ? nil : $0 } ?? (q.isEmpty ? "active" : "all")
            let areaFilter = BrowseAreaFilter.parse(
                areaValues: query["area"].map { [$0] } ?? [],
                includeValues: query["include_area"].map { [$0] } ?? [],
                excludeValues: query["exclude_area"].map { [$0] } ?? []
            )
            let hidden = cachedHiddenAreas()
            let limit: Int = {
                guard let raw = query["limit"], !raw.isEmpty else { return 50 }
                if raw == "all" { return .max }
                return max(1, Int(raw) ?? 50)
            }()
            let isActiveOnly = ["active", "open", "waiting"].contains(stateParam)
            let areaPool = isActiveOnly ? list.tasks.filter { !$0.isClosed } : list.tasks
            let areas = Array(Set(areaPool.compactMap(\.area))).sorted()
            let hasNoArea = areaPool.contains { $0.area == nil }

            let matched = filterOfflineTasks(
                list.tasks,
                state: stateParam,
                areaFilter: areaFilter,
                hiddenByDefault: hidden,
                text: q
            )
            let ordered = matched.sorted { a, b in
                if a.isClosed != b.isClosed { return !a.isClosed }
                if a.isClosed {
                    return (a.closedAt ?? a.updatedAt) > (b.closedAt ?? b.updatedAt)
                }
                return a.createdAt < b.createdAt
            }
            let total = ordered.count
            let page = ordered.prefix(limit).map { task -> BrowseItem in
                let detail = state.snapshots[Self.key("/tasks/" + task.id)]
                    .flatMap { try? API.decoder.decode(TaskView.self, from: $0.data) }
                return BrowseItem(task: task, status: task.isClosed ? nil : detail?.status)
            }
            let extraNamed: [String] = switch areaFilter {
            case .only(let s): s.filter { $0 != "none" }
            case .delta(let inc, _): inc.filter { $0 != "none" }
            }
            let knownNamed = Array(Set(areas + extraNamed)).sorted()
            let hiddenByDefault = knownNamed.filter { hidden.contains($0) }
            let selected = areaFilter.selectedAreas(
                allAreas: knownNamed,
                hasNoArea: hasNoArea,
                hiddenByDefault: hidden
            ).sorted()
            let view = BrowseView(
                state: stateParam,
                area: areaFilter.singleExplicitArea,
                q: q,
                items: Array(page),
                total: total,
                moreCount: max(0, total - page.count),
                areas: areas,
                hasNoArea: hasNoArea,
                hiddenByDefault: hiddenByDefault,
                selectedAreas: selected,
                isDefaultAreas: areaFilter.isDefault
            )
            return try? API.encoder.encode(view)
        }
        return nil
    }

    private func cachedHiddenAreas() -> Set<String> {
        var candidates: [(Date, Set<String>)] = []
        for key in [Self.key("/areas", ["all": "1"]), Self.key("/areas")] {
            if let snap = state.snapshots[key],
               let list = try? API.decoder.decode(AreaSettingsList.self, from: snap.data) {
                candidates.append((snap.savedAt, Set(list.areas.filter(\.hiddenByDefault).map(\.area))))
            }
        }
        if let snap = state.snapshots[Self.key("/now")],
           let now = try? API.decoder.decode(NowView.self, from: snap.data),
           let hidden = now.hiddenByDefault {
            candidates.append((snap.savedAt, Set(hidden)))
        }
        return candidates.max(by: { $0.0 < $1.0 })?.1 ?? []
    }

    /// Applies an acknowledged area-setting mutation to cached area/Now snapshots and clears stale
    /// browse pages so offline synthesis immediately reflects the change.
    func recordAreaSetting(_ setting: AreaSetting) throws {
        guard active else { throw CancellationError() }
        var next = state
        let nowDate = Date.now
        for key in [Self.key("/areas", ["all": "1"]), Self.key("/areas")] {
            guard let snap = next.snapshots[key],
                  var list = try? API.decoder.decode(AreaSettingsList.self, from: snap.data) else { continue }
            if let i = list.areas.firstIndex(where: { $0.area == setting.area }) {
                list.areas[i] = setting
            } else {
                list.areas.append(setting)
                list.areas.sort { $0.area < $1.area }
            }
            if let encoded = try? API.encoder.encode(list) {
                next.snapshots[key] = Snapshot(data: encoded, savedAt: nowDate)
            }
        }
        let nowKey = Self.key("/now")
        if let snap = next.snapshots[nowKey],
           var nowView = try? API.decoder.decode(NowView.self, from: snap.data) {
            var hidden = Set(nowView.hiddenByDefault ?? [])
            if setting.hiddenByDefault { hidden.insert(setting.area) } else { hidden.remove(setting.area) }
            nowView.hiddenByDefault = hidden.sorted()
            if let encoded = try? API.encoder.encode(nowView) {
                next.snapshots[nowKey] = Snapshot(data: encoded, savedAt: nowDate)
            }
        }
        next.snapshots = next.snapshots.filter { !$0.key.hasPrefix("/browse?") }
        try commit(next)
    }

    private func filterOfflineTasks(
        _ tasks: [TaskItem],
        state: String?,
        area: String? = nil,
        areaFilter: BrowseAreaFilter? = nil,
        hiddenByDefault: Set<String> = [],
        text: String?
    ) -> [TaskItem] {
        let needle = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return tasks.filter { task in
            guard state.map({ task.matches(state: $0) }) ?? true else { return false }
            if let areaFilter {
                guard areaFilter.matches(area: task.area, hiddenByDefault: hiddenByDefault) else { return false }
            } else {
                guard task.matches(area: area) else { return false }
            }
            guard !needle.isEmpty else { return true }
            let detail = self.state.snapshots[Self.key("/tasks/" + task.id)]
                .flatMap { try? API.decoder.decode(TaskView.self, from: $0.data) }
            let haystack = [task.title, task.brief, task.nextAction, task.waiting?.for ?? "", task.question?.prompt ?? ""]
                + (detail?.activity?.map(\.body) ?? [])
            return haystack.contains { $0.lowercased().contains(needle) }
        }
    }

    func save(_ data: Data, path: String, query: [String: String] = [:]) throws {
        guard active else { throw CancellationError() }
        var next = state
        next.snapshots[Self.key(path, query)] = Snapshot(data: data, savedAt: .now)
        if path == "/me", query.isEmpty,
           let me = try? API.decoder.decode(Me.self, from: data),
           me.agent == nil, let uid = me.user?.id, !uid.isEmpty {
            next.userId = uid
        }
        if path == "/tasks", query.isEmpty, let list = try? API.decoder.decode(TaskList.self, from: data) {
            let allowed = Set(list.tasks.map(\.id))
            next.snapshots = next.snapshots.filter { key, snapshot in
                if key.hasPrefix("/tasks/") {
                    guard let view = try? API.decoder.decode(TaskView.self, from: snapshot.data) else { return false }
                    return allowed.contains(view.task.id)
                }
                if key.hasPrefix("/now?") {
                    guard let now = try? API.decoder.decode(NowView.self, from: snapshot.data) else { return false }
                    let ids = (now.plan.map { $0.item.id } + now.urgent.map(\.id) + now.newItems.map(\.id) + now.also.map(\.id))
                    return ids.allSatisfy { allowed.contains($0) }
                }
                // Drop prior filtered/search/browse lists: build them from the fresh full list instead.
                return (!key.hasPrefix("/tasks?") || key == Self.key("/tasks")) && !key.hasPrefix("/browse?")
            }
        }
        try commit(next)
    }

    func enqueue(method: String, path: String, body: Data) throws -> Pending {
        guard active else { throw CancellationError() }
        var item = Pending(method: method, path: resolve(path: path), body: body)
        var json = item.json
        if let parent = json["parent_id"] as? String { json["parent_id"] = resolve(id: parent) }
        // A screen opened before its capture synced still holds the stand-in's revision.
        let given = path.split(separator: "/").dropFirst().first.map(String.init) ?? ""
        if json["expected_revision"] as? Int == 0, let captured = state.captured?[given] {
            json["expected_revision"] = captured.revision
        }
        if !NSDictionary(dictionary: json).isEqual(to: item.json) { item.json = json }
        if item.operation != .create {
            item.base = savedTask(item.taskID, revision: item.expectedRevision)
            item.taskTitle = title(of: item.taskID)
        }
        var next = state
        next.pending.append(item)
        try commit(next)
        return item
    }

    /// Drops a change. Changes to a capture that will now never exist go with it.
    func remove(_ id: String) throws {
        var next = state
        var gone: Set<String> = []
        next.pending.removeAll { item in
            let orphan = gone.contains(item.taskID) || item.localParentID.map(gone.contains) == true
            guard item.id == id || orphan else { return false }
            rejectedErrors.removeValue(forKey: item.id)
            if item.operation == .create { gone.insert(item.taskID) }
            return true
        }
        try commit(next)
    }

    /// Sends a refused change again. A conflict is first aimed at the task as it is now, so this
    /// overwrites what the other side did to the fields that clash. An answer to a question that
    /// has gone can't be, so it is added as a note.
    func retry(_ id: String) throws {
        var next = state
        if let i = next.pending.firstIndex(where: { $0.id == id }) {
            if let conflict = next.pending[i].conflict {
                if next.pending[i].operation == .answer { next.pending[i].answerAsNote() }
                next.pending[i].rebase(onto: conflict.current)
            }
            next.pending[i].problem = nil
        }
        try commit(next)
    }

    /// Settles a conflict the other way: their version of what clashes, and the rest of this change.
    func keepTheirs(_ id: String) throws {
        guard let i = state.pending.firstIndex(where: { $0.id == id }), let conflict = state.pending[i].conflict else { return }
        var item = state.pending[i]
        guard item.yield(conflict.fields, to: conflict.current) else { return try remove(id) }
        var next = state
        next.pending[i] = item
        try commit(next)
    }

    func setCursor(_ cursor: String?) throws {
        guard state.cursor != cursor else { return }
        var next = state
        next.cursor = cursor
        try commit(next)
    }

    /// The tasks whose saved page is missing or out of date, given the ids the feed says changed.
    /// A page also shows tasks linked to it (its parent, parts and blockers), and those change
    /// without touching it. So a page that mentions a changed task counts, as does one a changed
    /// task now points at.
    /// Pins and snoozes made elsewhere aren't in the feed at all; `now` gives them away. One it
    /// doesn't show (a snoozed task isn't on Now) stays as saved until its page is opened online.
    func staleDetails(in tasks: [TaskItem], changed: Set<String>, now: NowView?) -> [TaskItem] {
        let onNow = now.map { Dictionary($0.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        let linked = tasks.filter { changed.contains($0.id) }.flatMap { [$0.parentId, $0.waiting?.taskId].compactMap { $0 } }
        let stale = changed.union(linked)
        return tasks.filter { task in
            guard !Pending.isLocal(task.id) else { return false }
            guard !stale.contains(task.id), let page = state.snapshots[Self.key("/tasks/" + task.id)],
                  let view = savedView(task.id), view.task.revision == task.revision
            else { return true }
            if let onNow {
                let item = onNow[task.id]
                if view.status.pinned != (item?.pinned ?? false) { return true }
                if let item, item.snoozedUntil != view.status.snoozedUntil { return true }
            }
            guard !changed.isEmpty else { return false }
            let words = String(decoding: page.data, as: UTF8.self).split { !($0.isLetter || $0.isNumber) }
            return words.contains { changed.contains(String($0)) }
        }
    }

    func clear(deleteFile: Bool = true) {
        active = false
        state.snapshots = [:]
        state.pending = []
        responses = [:]
        rejectedErrors = [:]
        guard deleteFile else { return }
        do { if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) } }
        catch { storageError = "Couldn't remove saved data: \(error.localizedDescription)" }
    }

    /// Saves unsynced edits for this verified `(server, userId)` so an expired sign-in can
    /// recover them once the same account signs back in to the same server.
    func preservePending(for userId: String) throws {
        guard active, !state.pending.isEmpty, !userId.isEmpty else { return }
        try Self.writePreservedPending(
            state.pending,
            captured: state.captured,
            server: state.server,
            userId: userId,
            in: file.deletingLastPathComponent()
        )
    }

    /// Restores any pending edits preserved across an earlier authentication expiry for this
    /// exact `(server, userId)`, committing them before removing the recovery file so each
    /// edit is recovered at most once.
    @discardableResult
    func restorePreservedPending(for userId: String) throws -> Int {
        guard active, !userId.isEmpty else { return 0 }
        let directory = file.deletingLastPathComponent()
        let canonical = Self.canonicalServer(state.server)
        let target = Self.preservedFile(server: canonical, userId: userId, in: directory)
        guard FileManager.default.fileExists(atPath: target.path) else { return 0 }
        let data = try Data(contentsOf: target)
        guard let preserved = try? JSONDecoder().decode(PreservedOutbox.self, from: data),
              Self.canonicalServer(preserved.server) == canonical,
              preserved.userId == userId
        else { return 0 }
        if preserved.pending.isEmpty {
            try? FileManager.default.removeItem(at: target)
            return 0
        }
        var next = state
        let existingIDs = Set(next.pending.map(\.id))
        let restored = preserved.pending.filter { !existingIDs.contains($0.id) }
        if !restored.isEmpty {
            next.pending = restored + next.pending
        }
        if let oldCaptured = preserved.captured {
            var mergedCaptured = next.captured ?? [:]
            for (k, v) in oldCaptured where mergedCaptured[k] == nil {
                mergedCaptured[k] = v
            }
            next.captured = mergedCaptured
        }
        try commit(next)
        try? FileManager.default.removeItem(at: target)
        return restored.count
    }

    static func discardPreservedPending(server: String, userId: String, in directory: URL = defaultDirectory) {
        guard !userId.isEmpty else { return }
        let target = preservedFile(server: canonicalServer(server), userId: userId, in: directory)
        try? FileManager.default.removeItem(at: target)
    }

    /// Rescues pending edits from orphaned `offline-*.json` files left behind when Keychain
    /// credentials were cleared outside the main session (e.g. a widget or background refresh 401),
    /// then deletes the orphaned files so signed-out snapshots do not linger on disk.
    static func rescueOrphanedStores(in directory: URL = defaultDirectory) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for url in files where url.lastPathComponent.hasPrefix("offline-") && url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let saved = try? JSONDecoder().decode(State.self, from: data),
               !saved.pending.isEmpty,
               let userId = verifiedUserId(in: saved) {
                do {
                    try writePreservedPending(
                        saved.pending,
                        captured: saved.captured,
                        server: saved.server,
                        userId: userId,
                        in: directory
                    )
                    try? FileManager.default.removeItem(at: url)
                } catch {
                    continue
                }
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func resetAll(in directory: URL = defaultDirectory) {
        if let current, current.file.deletingLastPathComponent() == directory {
            current.clear()
            self.current = nil
        }
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for url in files where url.pathExtension == "json"
            && (url.lastPathComponent.hasPrefix("offline-") || url.lastPathComponent.hasPrefix("pending-")) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func writePreservedPending(
        _ pending: [Pending],
        captured: [String: Captured]?,
        server: String,
        userId: String,
        in directory: URL
    ) throws {
        guard !pending.isEmpty, !userId.isEmpty else { return }
        let canonical = canonicalServer(server)
        let target = preservedFile(server: canonical, userId: userId, in: directory)
        var merged = pending
        var mergedCaptured = captured ?? [:]
        if FileManager.default.fileExists(atPath: target.path),
           let existingData = try? Data(contentsOf: target),
           let existing = try? JSONDecoder().decode(PreservedOutbox.self, from: existingData),
           canonicalServer(existing.server) == canonical,
           existing.userId == userId {
            let seen = Set(merged.map(\.id))
            merged = existing.pending.filter { !seen.contains($0.id) } + merged
            for (k, v) in existing.captured ?? [:] where mergedCaptured[k] == nil {
                mergedCaptured[k] = v
            }
        }
        let payload = PreservedOutbox(
            server: canonical,
            userId: userId,
            pending: merged,
            captured: mergedCaptured.isEmpty ? nil : mergedCaptured
        )
        try writeProtected(try JSONEncoder().encode(payload), to: target, directory: directory)
    }

    private static func writeProtected(_ data: Data, to target: URL, directory: URL) throws {
        var directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        // Apply attributes before the durable write, so attribute failure cannot report
        // failure after an outbox item was already saved on disk.
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func commit(_ next: State) throws {
        guard active else { throw CancellationError() }
        if unreadable { throw APIError.server(storageError ?? "Saved data is unavailable.") }
        do {
            try Self.writeProtected(
                try JSONEncoder().encode(next),
                to: file,
                directory: file.deletingLastPathComponent()
            )
            state = next
            storageError = nil
        } catch {
            storageError = "Couldn't save on this phone. \(error.localizedDescription)"
            throw APIError.server(storageError!)
        }
    }

    /// Sends what it can, in order. A change that was refused holds back only later changes to
    /// the same task, so one conflict never stops the rest from syncing.
    func sync(send: (Pending) async throws -> Data) async throws {
        guard active, !syncing else { return }
        syncing = true
        defer { syncing = false }
        var merges: [String: Int] = [:]
        while active, let item = nextToSend() {
            do {
                let data = try await send(item)
                guard active else { return }
                try acknowledge(item, data)
                settled += 1
                offline = false
            } catch APIError.transport {
                offline = true
                return
            } catch APIError.unauthenticated {
                throw APIError.unauthenticated
            } catch is CancellationError {
                return
            } catch APIError.conflict(let message, let current) {
                guard active else { return }
                merges[item.id, default: 0] += 1
                // Someone may be editing at this very moment; don't chase them forever.
                try mergeConflict(item, current: merges[item.id, default: 0] > 5 ? nil : current, message: message)
                settled += 1
            } catch {
                guard active else { return }
                var next = state
                if let i = next.pending.firstIndex(where: { $0.id == item.id }) {
                    next.pending[i].problem = error.localizedDescription
                    switch error {
                    case APIError.server, APIError.forbidden, APIError.notFound:
                        next.pending[i].rejected = true
                        rejectedErrors[item.id] = error as? APIError
                    default:
                        break
                    }
                }
                try commit(next)
                settled += 1
            }
        }
    }

    private func nextToSend() -> Pending? {
        var held: Set<String> = []
        for item in state.pending {
            if item.problem == nil, !held.contains(item.taskID), item.localParentID.map(held.contains) != true { return item }
            held.insert(item.taskID)
        }
        return nil
    }

    private func acknowledge(_ item: Pending, _ data: Data) throws {
        var view = try API.decoder.decode(TaskView.self, from: data)
        let original = item.json
        var next = state
        next.pending.removeAll { $0.id == item.id }
        if item.operation == .create {
            var captured = next.captured ?? [:]
            captured[item.taskID] = Captured(id: view.task.id, revision: view.task.revision)
            next.captured = captured
            for i in next.pending.indices {
                var json = next.pending[i].json
                if next.pending[i].taskID == item.taskID {
                    next.pending[i].path = next.pending[i].path.replacingOccurrences(of: item.taskID, with: view.task.id)
                    if json["expected_revision"] != nil { json["expected_revision"] = view.task.revision }
                    next.pending[i].json = json
                    next.pending[i].base = view.task
                } else if next.pending[i].localParentID == item.taskID {
                    json["parent_id"] = view.task.id
                    next.pending[i].json = json
                }
            }
        } else if let revision = item.expectedRevision, view.task.revision <= revision + 1 {
            // Later edits made against the same saved revision can follow our own edit.
            // Never remove the check: a remote edit after this response still conflicts. A jump
            // of more than one means someone else's edit is in there too, so leave those to merge.
            for i in next.pending.indices where next.pending[i].taskID == view.task.id {
                if var base = next.pending[i].base {
                    for field in item.touched { Pending.copy(field, from: view.task, to: &base) }
                    next.pending[i].base = base
                }
                if next.pending[i].expectedRevision == revision {
                    // The server ignores a second completion, and would drop its note with it.
                    if next.pending[i].merge(onto: view.task) == .noteOnly { _ = next.pending[i].keepOnlyNote() }
                    var json = next.pending[i].json
                    json["expected_revision"] = view.task.revision
                    next.pending[i].json = json
                }
            }
        }
        let detailKey = Self.key("/tasks/" + view.task.id)
        // Mutation responses omit history, parts and parent ref; retain downloaded detail
        // fields until a detail GET can replace them with the authoritative response.
        var snapshotData = data
        if let saved = state.snapshots[detailKey],
           let previous = try? API.decoder.decode(TaskView.self, from: saved.data) {
            var changed = false
            if view.activity == nil, let activity = previous.activity {
                view.activity = activity
                changed = true
            }
            if view.parts == nil, original["open_parts"] == nil, let parts = previous.parts {
                view.parts = parts
                changed = true
            }
            if view.partOf == nil, let partOf = previous.partOf,
               view.task.parentId == partOf.id {
                view.partOf = partOf
                changed = true
            }
            if changed {
                snapshotData = try API.encoder.encode(view)
            }
        }
        next.snapshots[detailKey] = Snapshot(data: snapshotData, savedAt: .now)
        absorb(view.task, status: view.status, after: [item], into: &next)
        try commit(next)
        remember(data, for: item.id)
    }

    /// A 409 means the task moved on, not that this change is wrong. Send it again if it still
    /// applies, drop it if the task is already that way, and ask only when both sides overlap.
    private func mergeConflict(_ item: Pending, current: TaskItem?, message: String) throws {
        var next = state
        guard let i = next.pending.firstIndex(where: { $0.id == item.id }) else { return }
        guard let current, current.id == item.taskID else {
            next.pending[i].problem = APIError.conflict(message).localizedDescription
            return try commit(next)
        }
        absorb(current, status: nil, after: [], into: &next)
        let detailKey = Self.key("/tasks/" + current.id)
        var view = next.snapshots[detailKey].flatMap { try? API.decoder.decode(TaskView.self, from: $0.data) }
            ?? TaskView(task: current, status: .unknown)
        view.task = current
        view.task.openParts = current.openParts ?? savedTask(current.id, revision: nil)?.openParts
        let merged = item.merge(onto: current)
        switch merged {
        case .rebase: next.pending[i].rebase(onto: current)
        case .noteOnly:
            _ = next.pending[i].keepOnlyNote()
            next.pending[i].rebase(onto: current)
        case .conflict(let fields):
            next.pending[i].conflict = Pending.Conflict(current: current, fields: fields)
            next.pending[i].problem = "This also changed somewhere else: \(fields.map(Pending.fieldName).joined(separator: ", "))."
        case .satisfied:
            next.pending.remove(at: i)
            // Later changes to the task carry on from what the server has.
            for j in next.pending.indices where next.pending[j].taskID == current.id && next.pending[j].expectedRevision == item.expectedRevision {
                next.pending[j].base = next.pending[j].base.map { base in
                    var base = base
                    for field in item.touched { Pending.copy(field, from: current, to: &base) }
                    return base
                }
            }
            if current.isClosed { view.status = .unknown }
        }
        let data = try API.encoder.encode(view)
        next.snapshots[detailKey] = Snapshot(data: data, savedAt: .now)
        try commit(next)
        if merged == .satisfied { remember(data, for: item.id) }
    }

    /// Responses are only for callers currently waiting; bound background replay memory.
    private func remember(_ data: Data, for id: String) {
        responses[id] = data
        while responses.count > 100, let old = responses.keys.first(where: { $0 != id }) {
            responses.removeValue(forKey: old)
        }
    }

    /// Writes a task the server just sent through every saved view, so losing the connection
    /// before the next refresh can't bring its old state back.
    private func absorb(_ task: TaskItem, status: TaskStatus?, after changes: [Pending], into next: inout State) {
        let listKey = Self.key("/tasks")
        if let saved = next.snapshots[listKey], var list = try? API.decoder.decode(TaskList.self, from: saved.data) {
            if let i = list.tasks.firstIndex(where: { $0.id == task.id }) { list.tasks[i] = task }
            else { list.tasks.append(task) }
            if let data = try? API.encoder.encode(list) { next.snapshots[listKey] = Snapshot(data: data, savedAt: saved.savedAt) }
            // Filtered lists and searches are rebuilt from the full one.
            next.snapshots = next.snapshots.filter { key, _ in
                !key.hasPrefix("/browse?") && (!key.hasPrefix("/tasks?") || key == listKey)
            }
        }
        let place = task.isClosed && changes.isEmpty ? .gone : Pending.nowPlace(task, after: changes, me: me)
        for (key, saved) in next.snapshots where key.hasPrefix("/now?") {
            guard var now = try? API.decoder.decode(NowView.self, from: saved.data) else { continue }
            now.update(task, pinned: status?.pinned, place: place)
            if let data = try? API.encoder.encode(now) { next.snapshots[key] = Snapshot(data: data, savedAt: saved.savedAt) }
        }
    }

    func invalidateSnapshots() throws {
        var next = state
        next.snapshots.removeAll()
        next.cursor = nil
        try commit(next)
    }

    /// The server says this task is gone or no longer visible here.
    func forget(taskID: String) throws {
        var next = state
        next.snapshots[Self.key("/tasks/" + taskID)] = nil
        for (key, saved) in state.snapshots {
            if key.hasPrefix("/now?"), var now = try? API.decoder.decode(NowView.self, from: saved.data) {
                now.remove(taskID)
                next.snapshots[key]?.data = try API.encoder.encode(now)
            } else if key.hasPrefix("/tasks?"), var list = try? API.decoder.decode(TaskList.self, from: saved.data) {
                list.tasks.removeAll { $0.id == taskID }
                next.snapshots[key]?.data = try API.encoder.encode(list)
            } else if key.hasPrefix("/browse?") {
                next.snapshots[key] = nil
            } else if key.hasPrefix("/tasks/"), var view = try? API.decoder.decode(TaskView.self, from: saved.data),
                      view.parts?.contains(where: { $0.id == taskID }) == true || view.partOf?.id == taskID {
                view.parts?.removeAll { $0.id == taskID }
                if view.partOf?.id == taskID { view.partOf = nil }
                next.snapshots[key]?.data = try API.encoder.encode(view)
            }
        }
        try commit(next)
    }

    func setOffline(_ value: Bool) {
        offline = value
        if !value { reachabilityGeneration &+= 1 }
    }
}

// MARK: Laying waiting changes over what the server said

extension OfflineStore {
    /// The signed-in person, as last saved.
    private var me: String {
        state.snapshots[Self.key("/me")].flatMap { try? API.decoder.decode(Me.self, from: $0.data) }?.user?.id ?? ""
    }

    func resolve(id: String) -> String { state.captured?[id]?.id ?? id }

    func resolve(path: String) -> String {
        guard path.hasPrefix("/tasks/" + Pending.localPrefix) else { return path }
        var parts = path.split(separator: "/").map(String.init)
        parts[1] = resolve(id: parts[1])
        return "/" + parts.joined(separator: "/")
    }

    /// Changes shown before they sync. One the server refused isn't: the task is shown as it
    /// really is, next to the choice. A refused capture stays, because it exists nowhere else.
    private var shown: [Pending] { state.pending.filter { $0.problem == nil || $0.operation == .create } }

    private func savedView(_ id: String) -> TaskView? {
        state.snapshots[Self.key("/tasks/" + id)].flatMap { try? API.decoder.decode(TaskView.self, from: $0.data) }
    }

    /// The task as the server last sent it, optionally only at an exact revision.
    private func savedTask(_ id: String, revision: Int?) -> TaskItem? {
        func fits(_ task: TaskItem) -> Bool { task.id == id && (revision == nil || task.revision == revision) }
        if let task = savedView(id)?.task, fits(task) { return task }
        if let list = state.snapshots[Self.key("/tasks")].flatMap({ try? API.decoder.decode(TaskList.self, from: $0.data) }),
           let task = list.tasks.first(where: fits) { return task }
        for (key, saved) in state.snapshots {
            if key.hasPrefix("/now?"), let now = try? API.decoder.decode(NowView.self, from: saved.data),
               let task = now.items.first(where: { fits($0.task) })?.task { return task }
            if key.hasPrefix("/browse?"), let view = try? API.decoder.decode(BrowseView.self, from: saved.data),
               let task = view.items.first(where: { fits($0.task) })?.task { return task }
            if key.hasPrefix("/tasks/"), let view = try? API.decoder.decode(TaskView.self, from: saved.data),
               let task = view.parts?.first(where: fits) { return task }
        }
        return nil
    }

    private func title(of id: String) -> String? {
        if let capture = state.pending.first(where: { $0.operation == .create && $0.taskID == id }) {
            return capture.capturedTask(me: me).title
        }
        return savedTask(id, revision: nil)?.title
    }

    /// An unsynced capture's own page.
    private func capture(at path: String) -> TaskView? {
        guard active, path.hasPrefix("/tasks/" + Pending.localPrefix),
              let item = state.pending.first(where: { $0.operation == .create && "/tasks/" + $0.taskID == path })
        else { return nil }
        return overlay(TaskView(task: item.capturedTask(me: me), status: .unknown, activity: []))
    }

    /// `data` is an answer to GET `path`, saved or fresh.
    func overlaid(_ data: Data, path: String, query: [String: String] = [:]) -> Data {
        guard !shown.isEmpty else { return data }
        func laid<T: Codable>(_ change: (T) -> T) -> Data {
            guard let value = try? API.decoder.decode(T.self, from: data), let out = try? API.encoder.encode(change(value))
            else { return data }
            return out
        }
        switch path {
        case "/now": return laid { (now: NowView) in self.overlay(now) }
        case "/tasks": return laid { (list: TaskList) in self.overlay(list, query: query) }
        case "/browse": return laid { (view: BrowseView) in self.overlay(view, query: query) }
        default:
            let parts = path.split(separator: "/")
            guard parts.count == 2, parts[0] == "tasks" else { return data }
            // A detail nothing here touches keeps exactly what the server sent.
            guard let view = try? API.decoder.decode(TaskView.self, from: data) else { return data }
            let ids = Set(shown.flatMap { [$0.taskID, $0.json["parent_id"] as? String ?? ""] })
            guard ids.contains(view.task.id) || view.parts?.contains(where: { ids.contains($0.id) }) == true else { return data }
            return (try? API.encoder.encode(overlay(view))) ?? data
        }
    }

    private func changes(to id: String) -> [Pending] { shown.filter { $0.taskID == id && $0.operation != .create } }

    private func laidOver(_ task: TaskItem) -> TaskItem {
        var task = task
        for change in changes(to: task.id) { change.apply(to: &task, me: me) }
        return task
    }

    private func overlay(_ view: TaskView) -> TaskView {
        var view = view
        let id = view.task.id
        view.task = laidOver(view.task)
        for (n, change) in changes(to: id).enumerated() {
            change.apply(to: &view.status)
            if let entry = change.activity(id: -1 - n, me: me) { view.activity = (view.activity ?? []) + [entry] }
        }
        let added = shown.filter { $0.operation == .create && $0.json["parent_id"] as? String == id }
        if !added.isEmpty || view.parts?.contains(where: { !changes(to: $0.id).isEmpty }) == true {
            var parts = (view.parts ?? []) + added.map { $0.capturedTask(me: me) }
            let before = parts.filter { !$0.isClosed }.count - added.count
            parts = parts.map(laidOver)
            let open = (view.task.openParts ?? before) + parts.filter { !$0.isClosed }.count - before
            view.task.openParts = open > 0 ? open : nil
            view.parts = parts
        }
        return view
    }

    private func overlay(_ now: NowView) -> NowView {
        var now = now
        let ids = Set(shown.map(\.taskID))
        for item in now.items where ids.contains(item.id) {
            let changes = changes(to: item.id)
            var status = TaskStatus.unknown
            status.pinned = item.pinned
            for change in changes { change.apply(to: &status) }
            let task = laidOver(item.task)
            now.update(task, pinned: status.pinned, place: Pending.nowPlace(task, after: changes, me: me))
        }
        func inView(_ task: TaskItem) -> Bool {
            now.area.map { $0 == (task.area ?? "none") } ?? !(now.hiddenByDefault ?? []).contains(task.area ?? "none")
        }
        func item(_ task: TaskItem, pinned: Bool = false) -> QueueItem {
            QueueItem(task: task, why: "", label: "", urgent: false, stale: false, snoozedUntil: nil, pinned: pinned)
        }
        for capture in shown where capture.operation == .create {
            let task = laidOver(capture.capturedTask(me: me))
            guard inView(task), !task.isClosed, Pending.nowPlace(task, after: changes(to: task.id), me: me) ?? .stays == .stays
            else { continue }
            now.newItems.append(item(task))
        }
        // Unsnoozed, reopened or taken back: a task that wasn't on Now may belong there again.
        for id in ids.subtracting(now.items.map(\.id)).sorted() {
            guard let view = savedView(id).map(overlay), view.status.snoozedUntil == nil, inView(view.task),
                  Pending.nowPlace(view.task, after: changes(to: id), me: me) == .stays, view.task.isReady(for: me)
            else { continue }
            now.also.append(item(view.task, pinned: view.status.pinned))
        }
        return now
    }

    /// Every task with a waiting change, as it will look, whether or not a given list has it.
    private func changedTasks(_ given: [TaskItem]) -> [TaskItem] {
        var seen: Set<String> = []
        return shown.compactMap { change in
            guard seen.insert(change.taskID).inserted else { return nil }
            if change.operation == .create { return laidOver(change.capturedTask(me: me)) }
            return (given.first { $0.id == change.taskID } ?? savedTask(change.taskID, revision: nil)).map(laidOver)
        }
    }

    private func overlay(_ list: TaskList, query: [String: String]) -> TaskList {
        let changed = changedTasks(list.tasks)
        let fits = Set(filterOfflineTasks(changed, state: query["state"], area: query["area"], text: query["q"]).map(\.id))
        var tasks = list.tasks.compactMap { task -> TaskItem? in
            guard let new = changed.first(where: { $0.id == task.id }) else { return task }
            return fits.contains(task.id) ? new : nil
        }
        let present = Set(list.tasks.map(\.id))
        tasks += changed.filter { fits.contains($0.id) && !present.contains($0.id) }
        return TaskList(tasks: tasks)
    }

    private func overlay(_ view: BrowseView, query: [String: String]) -> BrowseView {
        var view = view
        let changed = changedTasks(view.items.map(\.task))
        let areas = BrowseAreaFilter.parse(
            areaValues: query["area"].map { [$0] } ?? [],
            includeValues: query["include_area"].map { [$0] } ?? [],
            excludeValues: query["exclude_area"].map { [$0] } ?? []
        )
        let fits = Set(filterOfflineTasks(
            changed, state: view.state, areaFilter: areas,
            hiddenByDefault: Set(view.hiddenByDefault ?? []), text: view.q
        ).map(\.id))
        let present = Set(view.items.map(\.id))
        let count = view.items.count
        view.items = view.items.compactMap { item in
            guard let new = changed.first(where: { $0.id == item.id }) else { return item }
            guard fits.contains(item.id) else { return nil }
            var item = item
            item.task = new
            if new.isClosed { item.status = nil }
            for change in changes(to: item.id) where item.status != nil { change.apply(to: &item.status!) }
            return item
        }
        // More of the list may be on the server; a task that was only paged out isn't new.
        let added = changed.filter {
            fits.contains($0.id) && !present.contains($0.id) && (view.moreCount == 0 || Pending.isLocal($0.id))
        }
        view.items = added.map { BrowseItem(task: $0, status: nil) } + view.items
        view.total = max(0, view.total + view.items.count - count)
        return view
    }
}

extension TaskStatus {
    /// For a task whose status only the server can work out.
    static let unknown = TaskStatus(available: true, label: "", followUpDue: false, claimLapsed: false, pinned: false)
}

extension NowView {
    var items: [QueueItem] { plan.map(\.item) + urgent + newItems + also }

    /// Shows a changed task where it belongs: in place, ticked, or no longer here. Nil leaves it
    /// as it was, tick included.
    mutating func update(_ task: TaskItem, pinned: Bool?, place: PendingChange.NowPlace?) {
        func put(_ item: inout QueueItem) {
            var new = task
            // List views name the parent; a single task doesn't.
            new.parentTitle = task.parentTitle ?? item.task.parentTitle
            new.parentDeadline = task.parentDeadline ?? item.task.parentDeadline
            item.task = new
            if let pinned { item.pinned = pinned }
        }
        for i in plan.indices where plan[i].id == task.id {
            put(&plan[i].item)
            if let place { plan[i].done = place == .ticked }
        }
        for list in [\NowView.urgent, \NowView.newItems, \NowView.also] {
            for i in self[keyPath: list].indices where self[keyPath: list][i].id == task.id { put(&self[keyPath: list][i]) }
            if let place, place != .stays { self[keyPath: list].removeAll { $0.id == task.id } }
        }
        if place == .gone { plan.removeAll { $0.id == task.id } }
    }

    mutating func remove(_ id: String) {
        plan.removeAll { $0.id == id }
        urgent.removeAll { $0.id == id }
        newItems.removeAll { $0.id == id }
        also.removeAll { $0.id == id }
    }
}
