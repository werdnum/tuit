import Foundation

// What a saved change means: how it looks on this phone before it syncs, and whether it still
// applies when the task has moved on. Pure functions over wire types; OfflineStore owns the state.

/// One change waiting in the outbox, exactly as it will be sent.
struct PendingChange: Codable, Identifiable {
    /// The task as the server has it, when this change turned out to overlap with someone else's.
    struct Conflict: Codable {
        var current: TaskItem
        /// Wire names of the fields both sides changed.
        var fields: [String]
    }

    var id = UUID().uuidString
    var method: String
    var path: String
    var body: Data
    var savedAt = Date.now
    var problem: String?
    // Optional, so an outbox saved by an older build still decodes.
    /// The task as it was on the server when this change was made: the common ancestor for a merge.
    var base: TaskItem?
    var conflict: Conflict?
    /// The title of the task it changes, to name it in the list of saved changes.
    var taskTitle: String?
    /// The server answered and said no, as opposed to an answer that couldn't be read.
    var rejected: Bool?

    enum Operation: Equatable {
        case create, edit, checkpoint, handoff, ask, answer, complete, skip, close, reopen, attach, snooze, pin
        case detach(String)
        case other
    }

    var operation: Operation {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.first == "tasks" else { return .other }
        switch (method, parts.count) {
        case ("POST", 1): return .create
        case ("PATCH", 2): return .edit
        case ("DELETE", 4) where parts[2] == "attachments": return .detach(parts[3])
        case ("POST", 3):
            switch parts[2] {
            case "checkpoint": return .checkpoint
            case "handoff": return .handoff
            case "question": return .ask
            case "answer": return .answer
            case "complete": return .complete
            case "skip": return .skip
            case "close": return .close
            case "reopen": return .reopen
            case "attachments": return .attach
            case "snooze": return .snooze
            case "pin": return .pin
            default: return .other
            }
        default: return .other
        }
    }

    static let localPrefix = "local-"
    static func isLocal(_ id: String) -> Bool { id.hasPrefix(localPrefix) }

    /// The task this changes. A capture has a stand-in id until the server gives it a real one.
    var taskID: String {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count > 1 ? parts[1] : Self.localPrefix + id
    }

    var json: [String: Any] {
        get { ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:] }
        set {
            if let data = try? JSONSerialization.data(withJSONObject: newValue, options: [.sortedKeys]) { body = data }
        }
    }

    var expectedRevision: Int? { json["expected_revision"] as? Int }
    /// The capture this one is part of, if that capture hasn't synced either.
    var localParentID: String? { (json["parent_id"] as? String).flatMap { Self.isLocal($0) ? $0 : nil } }

    var label: String {
        let json = json
        let what: String? = switch operation {
        case .create: nil
        case .edit: "Edit"
        case .checkpoint: json["state"] as? String == "waiting" ? "Waiting" : "Note"
        case .handoff: "Hand off"
        case .ask: "Question"
        case .answer: "Answer"
        case .complete: "Done"
        case .skip: "Skip"
        case .close: json["state"] as? String == "expired" ? "No longer relevant" : "Shelve"
        case .reopen: "Reopen"
        case .attach: "Attach a link"
        case .detach: "Remove a link"
        case .snooze: json["until"] is NSNull ? "Unsnooze" : "Snooze"
        case .pin: json["pinned"] as? Bool == true ? "Pin" : "Unpin"
        case .other: "\(method) \(path)"
        }
        if let what, let taskTitle { return "\(what): \(taskTitle)" }
        return json["title"] as? String
            ?? json["prompt"] as? String
            ?? json["answer"] as? String
            ?? json["note"] as? String
            ?? what
            ?? "\(method) \(path)"
    }
}

private extension Moment {
    /// Whether it has begun, as far as this phone can tell.
    var hasStarted: Bool {
        switch self {
        case .date(let day): day <= Fmt.day(.now)
        case .at(let text): Fmt.date(text).map { $0 <= .now } ?? false
        }
    }
}

extension TaskItem {
    /// Whether this person could act on it now. Routines are left to the server, which knows
    /// when they rest.
    func isReady(for me: String) -> Bool {
        state == "open" && (nextActor == .user(me) || nextActor == .anyone) && claim == nil && recurrence == nil
            && openPartCount == 0 && availableFrom?.hasStarted ?? true
    }
}

// MARK: Showing a change before it syncs

extension PendingChange {
    private var stamp: String { ISO8601DateFormatter().string(from: savedAt) }

    private func string(_ key: String) -> String? { json[key] as? String }

    /// The task this capture will become.
    func capturedTask(me: String) -> TaskItem {
        let json = json
        let (title, area) = Self.splitAreaTag(json["title"] as? String ?? "")
        return TaskItem(
            id: taskID, title: title, brief: "", nextAction: "", doneMeans: "", owner: me,
            visibility: "household", nextActor: .user(me), actorSince: stamp, state: "open", closeReason: "",
            area: area, requires: [], prefers: [], attachments: [],
            parentId: json["parent_id"] as? String,
            revision: 0, createdAt: stamp, updatedAt: stamp, createdBy: Author(user: me, agent: nil)
        )
    }

    func apply(to t: inout TaskItem, me: String) {
        let json = json
        func reopen() {
            t.state = "open"
            t.waiting = nil
            t.closedAt = nil
            t.closeReason = ""
        }
        func close(_ state: String, reason: String = "") {
            t.state = state
            t.closedAt = stamp
            t.closeReason = reason
            t.waiting = nil
            t.question = nil
            t.claim = nil
            if json["open_parts"] is String { t.openParts = nil }
        }
        func setActor(_ key: String) {
            guard let text = json[key] as? String else { return }
            let actor = Self.actor(text, me: me)
            if actor != t.nextActor {
                t.nextActor = actor
                t.actorSince = stamp
                t.question = nil
            }
        }
        if let v = json["next_action"] as? String { t.nextAction = v }
        if let v = json["brief"] as? String { t.brief = v }
        switch operation {
        case .edit:
            if let v = json["title"] as? String { t.title = v }
            if let v = json["done_means"] as? String { t.doneMeans = v }
            if let v = json["visibility"] as? String { t.visibility = v }
            if let v = json["area"] as? String { t.area = Self.area(v) }
            for (key, field) in Self.dateFields {
                guard let raw = json[key] else { continue }
                if raw is NSNull { t[keyPath: field] = nil }
                // Other wording ("in 3 weeks") is the server's to read, so the old date stays until then.
                else if let text = raw as? String, let m = Self.moment(text, from: savedAt) { t[keyPath: field] = m }
            }
        case .checkpoint:
            setActor("next_actor")
            if json["state"] as? String == "waiting", let w = json["waiting"] as? [String: Any] {
                reopen()
                t.state = "waiting"
                t.question = nil
                t.claim = nil
                t.waiting = Waiting(
                    kind: w["kind"] as? String ?? "reply", for: w["for"] as? String ?? "", taskId: w["task_id"] as? String,
                    since: stamp, followUp: (w["follow_up"] as? String).flatMap { Self.moment($0, from: savedAt) }
                )
            } else if json["state"] as? String == "open" {
                reopen()
            }
        case .handoff:
            setActor("to")
            reopen()
            t.question = nil
        case .ask:
            setActor("to")
            reopen()
            let prompt = json["prompt"] as? String ?? ""
            t.nextAction = prompt
            t.question = Question(
                prompt: prompt, options: (json["options"] as? [String] ?? []).map { QuestionOption(label: $0) },
                returnTo: .user(me), askedAt: stamp, askedBy: Author(user: me, agent: nil)
            )
        case .answer:
            guard let q = t.question else { return }
            t.nextActor = q.returnTo
            t.nextAction = "Decided: \(json["answer"] as? String ?? "")"
            t.question = nil
            reopen()
        case .complete:
            if t.recurrence != nil {
                t.lastDoneAt = Self.instant(json["at"] as? String, from: savedAt) ?? stamp
                reopen()
                t.claim = nil
            } else if t.state != "done" {
                close("done")
                t.closedAt = Self.instant(json["at"] as? String, from: savedAt) ?? stamp
            }
        case .skip: t.lastSkipAt = stamp
        case .close: close(json["state"] as? String ?? "shelved", reason: json["reason"] as? String ?? "")
        case .reopen: if t.state != "open" { reopen() }
        case .attach:
            let url = json["url"] as? String ?? ""
            if !t.attachments.contains(where: { $0.url == url }) {
                t.attachments.append(Attachment(
                    id: Self.localPrefix + id, url: url, title: json["title"] as? String ?? url, mimeType: "", addedAt: stamp
                ))
            }
        case .detach(let id): t.attachments.removeAll { $0.id == id }
        case .create, .snooze, .pin, .other: break
        }
    }

    func apply(to s: inout TaskStatus) {
        switch operation {
        case .snooze: s.snoozedUntil = Self.instant(string("until"), from: savedAt)
        case .pin: s.pinned = json["pinned"] as? Bool ?? s.pinned
        case .complete, .skip, .close, .reopen, .handoff, .answer, .ask:
            // The server's wording was about the task before this change.
            s.urgent = nil
            s.label = ""
            s.held = nil
            s.routine = nil
        case .checkpoint where json["state"] != nil:
            s.urgent = nil
            s.label = ""
            s.held = nil
        default: break
        }
    }

    /// The history line it will add. Edits, snoozes and pins say enough on the task itself.
    func activity(id: Int, me: String) -> ActivityEntry? {
        let kind: String
        let text: String
        switch operation {
        case .checkpoint, .handoff, .ask:
            kind = string("kind") ?? "note"
            text = string("note") ?? string("prompt") ?? "Handed off"
        case .answer:
            kind = "decision"
            text = [string("answer"), string("note")].compactMap { $0 }.joined(separator: "\n\n")
        case .complete:
            kind = "completion"
            text = string("note") ?? ""
        case .skip:
            kind = "skip"
            text = ""
        default: return nil
        }
        return ActivityEntry(
            id: id, kind: kind, body: text, happenedAt: stamp, recordedAt: stamp, author: Author(user: me, agent: nil)
        )
    }

    /// Where a changed task belongs on Now. Finishing leaves it ticked in place; passing it on,
    /// snoozing or closing it takes it off. Nil when none of the changes bear on that.
    enum NowPlace { case stays, ticked, gone }

    static func nowPlace(_ task: TaskItem, after changes: [PendingChange], me: String) -> NowPlace? {
        var place: NowPlace?
        for change in changes {
            switch change.operation {
            case .complete: place = .ticked
            case .reopen: place = .stays
            case .skip, .close: place = .gone
            case .snooze: place = change.json["until"] is NSNull ? .stays : .gone
            case .checkpoint, .handoff, .ask, .answer:
                guard change.json["state"] != nil || change.json["next_actor"] != nil || change.operation != .checkpoint
                else { continue }
                let mine = task.nextActor == .user(me) || task.nextActor == .anyone
                place = task.state == "open" && mine ? .stays : .gone
            default: continue
            }
        }
        return place
    }

    // MARK: Reading what the app sends, for display only

    static let dateFields: [(String, WritableKeyPath<TaskItem, Moment?>)] = [
        ("target", \.target), ("deadline", \.deadline), ("available_from", \.availableFrom), ("expires", \.expires),
    ]

    static func area(_ raw: String) -> String? {
        let clean = normalizeAreaFilter(raw)
        return clean.isEmpty ? nil : clean
    }

    static func actor(_ text: String, me: String) -> Actor {
        if text == "me" { return .user(me) }
        if text == "anyone" { return .anyone }
        if text.hasPrefix("agent:") { return .agent(String(text.dropFirst(6))) }
        return .user(text)
    }

    /// The dates the app itself sends: a calendar date, an instant, or a snooze menu word.
    static func moment(_ text: String, from: Date) -> Moment? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil { return .date(s) }
        if Fmt.date(text) != nil { return .at(text) }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Household.zone
        if s == "today" { return .date(Fmt.day(from)) }
        let days = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        let ahead: Int
        if s == "tomorrow" { ahead = 1 }
        else if let day = days.firstIndex(of: s.replacingOccurrences(of: "next ", with: "")) {
            // As the server reads them: "mon" on a Monday is today, "next mon" a week away.
            let days = (day + 1 - cal.component(.weekday, from: from) + 7) % 7
            ahead = days == 0 && s.hasPrefix("next ") ? 7 : days
        } else { return nil }
        return cal.date(byAdding: .day, value: ahead, to: from).map { .date(Fmt.day($0)) }
    }

    static func instant(_ text: String?, from: Date) -> String? {
        switch text.flatMap({ moment($0, from: from) }) {
        case .at(let s): return s
        case .date(let d):
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            f.timeZone = Household.zone
            return f.date(from: d).map { ISO8601DateFormatter().string(from: $0) }
        case nil: return nil
        }
    }

    /// As `splitAreaTag` in src/domain/types.ts: "#home fix it" or "fix it #home".
    static func splitAreaTag(_ raw: String) -> (String, String?) {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func tag(_ word: Substring) -> String? {
            guard word.range(of: "^#[A-Za-z0-9][A-Za-z0-9_-]{0,39}$", options: .regularExpression) != nil else { return nil }
            let area = word.dropFirst().lowercased()
            return area == "none" || area.allSatisfy(\.isNumber) ? nil : area
        }
        let words = title.split(whereSeparator: \.isWhitespace)
        guard words.count > 1, let first = words.first, let last = words.last else { return (title, nil) }
        if let area = tag(first) {
            return (title.dropFirst(first.count).trimmingCharacters(in: .whitespacesAndNewlines), area)
        }
        if let area = tag(last) {
            return (title.dropLast(last.count).trimmingCharacters(in: .whitespacesAndNewlines), area)
        }
        return (title, nil)
    }
}

// MARK: Merging with changes made elsewhere

extension PendingChange {
    enum Merge: Equatable {
        /// The task already is the way this change wanted it.
        case satisfied
        /// Nothing it touches was changed elsewhere: send it against the current revision.
        case rebase
        /// It is already done, so only the note is left to add.
        case noteOnly
        /// Both sides changed these fields: a person has to choose.
        case conflict([String])
    }

    /// The fields this change writes, by wire name.
    var touched: [String] {
        let json = json
        switch operation {
        case .edit: return json.keys.filter { !["expected_revision", "idempotency_key"].contains($0) }.sorted()
        case .checkpoint:
            // Passing a task on or setting it to wait also clears its question.
            let clears = json["next_actor"] != nil || json["state"] as? String == "waiting"
            return ["next_action", "brief", "next_actor", "state"].filter { json[$0] != nil } + (clears ? ["question"] : [])
        case .handoff: return ["next_actor", "state", "question"] + (json["next_action"] == nil ? [] : ["next_action"])
        case .ask, .answer: return ["next_actor", "state", "question", "next_action"]
        case .complete, .close, .reopen, .skip: return ["state", "question", "routine"]
        case .attach, .detach: return ["attachments"]
        case .create, .snooze, .pin, .other: return []
        }
    }

    static func differs(_ field: String, _ a: TaskItem, _ b: TaskItem) -> Bool {
        switch field {
        case "title": a.title != b.title
        case "brief": a.brief != b.brief
        case "next_action": a.nextAction != b.nextAction
        case "done_means": a.doneMeans != b.doneMeans
        case "visibility": a.visibility != b.visibility
        case "area": a.area != b.area
        case "target": a.target != b.target
        case "deadline": a.deadline != b.deadline
        case "available_from": a.availableFrom != b.availableFrom
        case "expires": a.expires != b.expires
        case "next_actor": a.nextActor != b.nextActor
        case "state": a.state != b.state || a.waiting != b.waiting
        case "question": a.question != b.question
        case "routine": a.lastDoneAt != b.lastDoneAt || a.lastSkipAt != b.lastSkipAt
        case "attachments": a.attachments != b.attachments
        default: true
        }
    }

    /// Copies one field, so a later change's ancestor includes this phone's own earlier one.
    static func copy(_ field: String, from: TaskItem, to: inout TaskItem) {
        switch field {
        case "title": to.title = from.title
        case "brief": to.brief = from.brief
        case "next_action": to.nextAction = from.nextAction
        case "done_means": to.doneMeans = from.doneMeans
        case "visibility": to.visibility = from.visibility
        case "area": to.area = from.area
        case "target": to.target = from.target
        case "deadline": to.deadline = from.deadline
        case "available_from": to.availableFrom = from.availableFrom
        case "expires": to.expires = from.expires
        case "next_actor": to.nextActor = from.nextActor
        case "state":
            to.state = from.state
            to.waiting = from.waiting
            to.closedAt = from.closedAt
            to.closeReason = from.closeReason
        case "question": to.question = from.question
        case "routine":
            to.lastDoneAt = from.lastDoneAt
            to.lastSkipAt = from.lastSkipAt
        case "attachments": to.attachments = from.attachments
        default: break
        }
    }

    /// Whether this change still applies to a task that has moved on since `base`.
    func merge(onto current: TaskItem) -> Merge {
        func changedElsewhere(_ field: String) -> Bool {
            guard let base else { return true }
            return Self.differs(field, base, current)
        }
        func overlap(_ fields: [String]) -> Merge {
            // Both sides landing on the same value isn't a conflict.
            var wanted = current
            apply(to: &wanted, me: base?.owner ?? current.owner)
            let both = fields.filter { changedElsewhere($0) && (Self.differs($0, wanted, current) || unreadableDate($0)) }
            return both.isEmpty ? .rebase : .conflict(both)
        }
        switch operation {
        case .edit, .checkpoint, .handoff, .ask: return overlap(touched)
        case .answer: return !current.isClosed && !changedElsewhere("question") ? .rebase : .conflict(["question"])
        case .complete:
            if current.recurrence == nil, current.state == "done" {
                return (json["note"] as? String)?.isEmpty == false ? .noteOnly : .satisfied
            }
            return current.isClosed ? .conflict(["state"]) : .rebase
        case .close:
            if current.state == json["state"] as? String { return .satisfied }
            return current.isClosed ? .conflict(["state"]) : .rebase
        case .reopen:
            if current.state == "open" { return .satisfied }
            return changedElsewhere("state") ? .conflict(["state"]) : .rebase
        case .skip: return changedElsewhere("routine") ? .satisfied : .rebase
        case .detach(let id): return current.attachments.contains { $0.id == id } ? .rebase : .satisfied
        case .create, .attach, .snooze, .pin, .other: return .rebase
        }
    }

    /// A date in words this phone can't read, so it can't tell whether both sides agree.
    private func unreadableDate(_ field: String) -> Bool {
        guard Self.dateFields.contains(where: { $0.0 == field }), let text = json[field] as? String else { return false }
        return Self.moment(text, from: savedAt) == nil
    }

    mutating func rebase(onto current: TaskItem) {
        var next = json
        next["expected_revision"] = current.revision
        json = next
        base = current
        problem = nil
        conflict = nil
        rejected = nil
    }

    /// Turns the change into just its note; false when it has none.
    mutating func keepOnlyNote() -> Bool {
        let json = json
        guard let note = json["note"] as? String, !note.isEmpty else { return false }
        method = "POST"
        path = "/tasks/\(taskID)/checkpoint"
        self.json = ["note": note, "idempotency_key": json["idempotency_key"] ?? UUID().uuidString]
        return true
    }

    /// Turns an answer whose question is gone or replaced into a note that says what it answered.
    /// Sent as an answer, it would be recorded as the decision on some other question.
    mutating func answerAsNote() {
        var next = json
        let answer = next["answer"] as? String ?? ""
        let line = base?.question.map { "Answered “\($0.prompt)”: \(answer)" } ?? "Answered: \(answer)"
        next["note"] = [line, next["note"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        json = next
        _ = keepOnlyNote()
    }

    /// Gives way on the fields that clash and keeps the rest; false when nothing is left to send.
    mutating func yield(_ fields: [String], to current: TaskItem) -> Bool {
        switch operation {
        case .edit, .checkpoint:
            var next = json
            // Keeping their question means not doing what would clear it.
            for field in fields + (fields.contains("question") ? ["next_actor", "state"] : []) { next[field] = nil }
            if next["state"] == nil { next["waiting"] = nil }
            json = next
            if operation == .edit, touched.isEmpty { return false }
        case .handoff where json["next_action"] != nil && !fields.contains("next_action"):
            // Not handed on, but the next action was a change of its own.
            let action = json["next_action"]
            if !keepOnlyNote() {
                method = "PATCH"
                path = "/tasks/\(taskID)"
                json = ["idempotency_key": json["idempotency_key"] ?? UUID().uuidString]
            }
            json["next_action"] = action
        default:
            guard keepOnlyNote() else { return false }
        }
        rebase(onto: current)
        return true
    }

    static func fieldName(_ field: String) -> String {
        switch field {
        case "next_action": "next action"
        case "done_means": "done means"
        case "available_from": "available from"
        case "next_actor": "whose turn it is"
        case "target": "aiming for"
        case "state": "status"
        default: field
        }
    }
}
