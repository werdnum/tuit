import Foundation

// Wire types for the REST API (`/api`). They mirror src/domain/types.ts and src/domain/views.ts;
// the server does all the interpreting (urgency, labels, recurrence), so these stay dumb.

/// A calendar date in the household zone, or an exact instant. Never interchangeable.
nonisolated enum Moment: Codable, Hashable, Sendable {
    case date(String)
    case at(String)

    private enum Keys: String, CodingKey { case date, at }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let d = try c.decodeIfPresent(String.self, forKey: .date) {
            self = .date(d)
        } else {
            self = .at(try c.decode(String.self, forKey: .at))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .date(let d): try c.encode(d, forKey: .date)
        case .at(let a): try c.encode(a, forKey: .at)
        }
    }
}

nonisolated enum Actor: Codable, Hashable, Sendable {
    case user(String)
    case agent(String)
    case anyone

    private enum Keys: String, CodingKey { case kind, user, agent }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "user": self = .user(try c.decode(String.self, forKey: .user))
        case "agent": self = .agent(try c.decode(String.self, forKey: .agent))
        default: self = .anyone
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .user(let u):
            try c.encode("user", forKey: .kind)
            try c.encode(u, forKey: .user)
        case .agent(let a):
            try c.encode("agent", forKey: .kind)
            try c.encode(a, forKey: .agent)
        case .anyone:
            try c.encode("anyone", forKey: .kind)
        }
    }
}

nonisolated struct Recurrence: Codable, Hashable, Sendable {
    var mode: String
    var everyDays: Int
}

nonisolated struct Waiting: Codable, Hashable, Sendable {
    var kind: String
    var `for`: String
    var taskId: String?
    var since: String
    var followUp: Moment?
}

nonisolated struct Attachment: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var url: String
    var title: String
    var mimeType: String
    var addedAt: String
}

nonisolated struct QuestionOption: Codable, Hashable, Identifiable, Sendable {
    var label: String
    var description: String? = nil
    var recommended: Bool? = nil
    var id: String { label }
}

nonisolated struct Question: Codable, Hashable, Sendable {
    var prompt: String
    var options: [QuestionOption]
    var returnTo: Actor
    var askedAt: String
    var askedBy: Author
}

nonisolated struct Author: Codable, Hashable, Sendable {
    var user: String?
    var agent: String?
}

nonisolated struct Claim: Codable, Hashable, Sendable {
    var id: String
    var agent: String
    var user: String?
    var expiresAt: String
    var sideEffects: Bool
}

/// Enough of another task to name and link it (parent, blocker, merge target).
nonisolated struct TaskRef: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var state: String
}

nonisolated struct TaskItem: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var brief: String
    var nextAction: String
    var doneMeans: String
    var owner: String
    var visibility: String
    var nextActor: Actor
    var actorSince: String
    var state: String
    var closeReason: String
    var closedAt: String?
    var waiting: Waiting?
    var availableFrom: Moment?
    var target: Moment?
    var deadline: Moment?
    var expires: Moment?
    var area: String?
    var requires: [String]
    var prefers: [String]
    var recurrence: Recurrence?
    var attachments: [Attachment]
    var question: Question? = nil
    /// The task this is a part of. One level: a part has no parts of its own.
    var parentId: String? = nil
    /// Parts still open or waiting; absent when there are none.
    var openParts: Int? = nil
    /// The parent's title, when a list view loaded it and the reader may see the parent.
    var parentTitle: String? = nil
    /// The parent's deadline, when a list view loaded it and the reader may see the parent.
    var parentDeadline: Moment? = nil
    var lastDoneAt: String?
    var lastSkipAt: String?
    var claim: Claim?
    var revision: Int
    var createdAt: String
    var updatedAt: String
    var createdBy: Author
    var mergedInto: String? = nil
    var externalKeys: [String: String]? = nil

    var isClosed: Bool { ["done", "expired", "shelved"].contains(state) }
    var isPrivate: Bool { visibility == "private" }
    var openPartCount: Int { openParts ?? 0 }

    func matches(state filter: String) -> Bool {
        switch filter {
        case "active": !isClosed
        case "closed": isClosed
        case "all", "": true
        default: filter.split(separator: ",").map(String.init).contains(self.state)
        }
    }

    func matches(area filter: String?) -> Bool {
        guard let filter, !filter.isEmpty else { return true }
        return (self.area?.lowercased() ?? "none") == normalizeAreaFilter(filter)
    }
}

/// Normalise an area filter string the same way the server does: lowercase, leading "#" optional.
nonisolated func normalizeAreaFilter(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("#") { s.removeFirst() }
    return s.lowercased()
}

nonisolated func areaDisplayName(_ area: String) -> String {
    area == "none" ? "no area" : "#\(area)"
}

enum BrowseState: String, CaseIterable, Identifiable, Codable, Hashable {
    case active, open, waiting, closed, done, expired, shelved, all

    /// Standard filter chips shown on Tasks; closed sub-states (`done`, `expired`, `shelved`)
    /// are appended only when selected (e.g. via a web link), matching `tasksPage` on the web.
    static let standardChips: [BrowseState] = [.active, .open, .waiting, .closed, .all]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .active: "Active"
        case .open: "Open"
        case .waiting: "Waiting"
        case .closed: "Closed"
        case .done: "Done"
        case .expired: "Expired"
        case .shelved: "Shelved"
        case .all: "All"
        }
    }

    var emptyWord: String {
        self == .all ? "" : rawValue
    }
}

struct BrowseItem: Codable, Hashable, Identifiable {
    var task: TaskItem
    var status: TaskStatus?

    var id: String { task.id }
}

/// Area selection for browsing tasks.
/// - `delta`: starts from the user's default-on areas (all non-hidden areas plus "none"), then
///   adds `include` and removes `exclude`.
/// - `only`: explicitly shows only the listed areas (may be empty when all are toggled off).
nonisolated enum BrowseAreaFilter: Equatable, Hashable, Sendable {
    case delta(include: Set<String> = [], exclude: Set<String> = [])
    case only(Set<String>)

    static let `default` = BrowseAreaFilter.delta()

    var isDefault: Bool {
        if case .delta(let include, let exclude) = self {
            return include.isEmpty && exclude.isEmpty
        }
        return false
    }

    var singleExplicitArea: String? {
        if case .only(let areas) = self, areas.count == 1 {
            return areas.first
        }
        return nil
    }

    var cacheKey: String {
        switch self {
        case .delta(let include, let exclude):
            return "d:\(include.sorted().joined(separator: ","))|\(exclude.sorted().joined(separator: ","))"
        case .only(let areas):
            return "o:\(areas.sorted().joined(separator: ","))"
        }
    }

    func queryParams() -> [String: String] {
        switch self {
        case .only(let areas):
            return ["area": areas.isEmpty ? "-" : areas.sorted().joined(separator: ",")]
        case .delta(let include, let exclude):
            var q: [String: String] = [:]
            if !include.isEmpty { q["include_area"] = include.sorted().joined(separator: ",") }
            if !exclude.isEmpty { q["exclude_area"] = exclude.sorted().joined(separator: ",") }
            return q
        }
    }

    func matches(area: String?, hiddenByDefault: Set<String>) -> Bool {
        let key = area ?? "none"
        switch self {
        case .only(let areas):
            return areas.contains(key)
        case .delta(let include, let exclude):
            if key == "none" { return !exclude.contains("none") }
            return (include.contains(key) || !hiddenByDefault.contains(key)) && !exclude.contains(key)
        }
    }

    func selectedAreas(allAreas: [String], hasNoArea: Bool, hiddenByDefault: Set<String>) -> Set<String> {
        switch self {
        case .only(let areas):
            return areas
        case .delta(let include, let exclude):
            var out = Set<String>()
            for a in Set(allAreas).union(include.filter { $0 != "none" }) {
                if (include.contains(a) || !hiddenByDefault.contains(a)) && !exclude.contains(a) {
                    out.insert(a)
                }
            }
            if hasNoArea && !exclude.contains("none") {
                out.insert("none")
            }
            return out
        }
    }

    func toggling(
        _ target: String,
        hiddenByDefault: Set<String>,
        allAreas: [String],
        hasNoArea: Bool
    ) -> BrowseAreaFilter {
        let key = normalizeAreaFilter(target)
        guard !key.isEmpty else { return self }
        var defaultOn = Set(allAreas.filter { !hiddenByDefault.contains($0) })
        if hasNoArea { defaultOn.insert("none") }

        switch self {
        case .only(var areas):
            if areas.contains(key) { areas.remove(key) } else { areas.insert(key) }
            return areas == defaultOn ? .default : .only(areas)
        case .delta(var include, var exclude):
            let isHidden = key != "none" && hiddenByDefault.contains(key)
            if isHidden {
                if include.contains(key) { include.remove(key) }
                else { include.insert(key); exclude.remove(key) }
            } else {
                if exclude.contains(key) { exclude.remove(key) }
                else { exclude.insert(key); include.remove(key) }
            }
            return .delta(include: include, exclude: exclude)
        }
    }

    static func parse(
        areaValues: [String] = [],
        includeValues: [String] = [],
        excludeValues: [String] = []
    ) -> BrowseAreaFilter {
        let trimmedAreas = areaValues.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !trimmedAreas.isEmpty {
            if trimmedAreas.count == 1 && trimmedAreas[0] == "-" {
                return .only([])
            }
            return .only(parseList(trimmedAreas))
        }
        return .delta(include: parseList(includeValues), exclude: parseList(excludeValues))
    }

    private static func parseList(_ values: [String]) -> Set<String> {
        var out = Set<String>()
        for raw in values {
            for part in raw.split(separator: ",") {
                let clean = normalizeAreaFilter(String(part))
                if !clean.isEmpty && clean != "-" { out.insert(clean) }
            }
        }
        return out
    }
}

struct BrowseView: Codable, Hashable {
    var state: String
    var area: String?
    var q: String
    var items: [BrowseItem]
    var total: Int
    var moreCount: Int
    var areas: [String]
    var hasNoArea: Bool
    var hiddenByDefault: [String]? = nil
    var selectedAreas: [String]? = nil
    var isDefaultAreas: Bool? = nil
}

struct AreaSetting: Codable, Hashable, Identifiable {
    var area: String
    var hiddenByDefault: Bool
    var defaultHiddenByDefault: Bool? = nil
    var userHiddenByDefault: Bool? = nil

    var id: String { area }
    var householdHidden: Bool { defaultHiddenByDefault ?? hiddenByDefault }
}

struct AreaSettingsList: Codable {
    var areas: [AreaSetting]
}

struct AreaSettingReply: Codable {
    var area: AreaSetting
}

struct TaskStatus: Codable, Hashable {
    struct Routine: Codable, Hashable {
        var dueAt: String
        var stale: Bool
        var label: String
    }

    var available: Bool
    var held: String?
    var label: String
    var urgent: String?
    var followUpDue: Bool
    var claimLapsed: Bool
    var routine: Routine?
    var snoozedUntil: String?
    var pinned: Bool
    var priority: String? = nil
}

nonisolated struct ActivityData: Codable, Hashable, Sendable {
    nonisolated struct StateTransition: Codable, Hashable, Sendable {
        var from: String? = nil
        var to: String? = nil
    }

    nonisolated struct WaitingInfo: Codable, Hashable, Sendable {
        var `for`: String? = nil
    }

    nonisolated struct QuestionInfo: Codable, Hashable, Sendable {
        var prompt: String? = nil
    }

    var handedTo: Actor? = nil
    var state: StateTransition? = nil
    var waiting: WaitingInfo? = nil
    var questionAsked: QuestionInfo? = nil
    var questionAnswer: QuestionInfo? = nil

    private enum CodingKeys: String, CodingKey {
        case handedTo, state, waiting, questionAsked, questionAnswer
    }

    init(
        handedTo: Actor? = nil,
        state: StateTransition? = nil,
        waiting: WaitingInfo? = nil,
        questionAsked: QuestionInfo? = nil,
        questionAnswer: QuestionInfo? = nil
    ) {
        self.handedTo = handedTo
        self.state = state
        self.waiting = waiting
        self.questionAsked = questionAsked
        self.questionAnswer = questionAnswer
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handedTo = try? c.decodeIfPresent(Actor.self, forKey: .handedTo)
        state = try? c.decodeIfPresent(StateTransition.self, forKey: .state)
        waiting = try? c.decodeIfPresent(WaitingInfo.self, forKey: .waiting)
        questionAsked = try? c.decodeIfPresent(QuestionInfo.self, forKey: .questionAsked)
        questionAnswer = try? c.decodeIfPresent(QuestionInfo.self, forKey: .questionAnswer)
    }
}

struct ActivityEntry: Codable, Hashable, Identifiable {
    var id: Int
    var kind: String
    var body: String
    var happenedAt: String
    var recordedAt: String
    var author: Author
    var data: ActivityData? = nil
}

/// `{task, status}` from every task mutation, plus `parts`, `part_of`, `activity`, and
/// relations (`waiting_on_this`, `merged_into_task`, `merged_from`) from GET /api/tasks/:id.
struct TaskView: Codable {
    var task: TaskItem
    var status: TaskStatus
    var parts: [TaskItem]? = nil
    var partOf: TaskRef? = nil
    var activity: [ActivityEntry]? = nil
    var waitingOnThis: [TaskRef]? = nil
    var mergedIntoTask: TaskRef? = nil
    var mergedFrom: [TaskRef]? = nil
}

nonisolated struct QueueItem: Codable, Hashable, Identifiable, Sendable {
    var task: TaskItem
    var why: String
    var label: String
    var urgent: Bool
    var stale: Bool
    var snoozedUntil: String?
    var pinned: Bool

    var id: String { task.id }
}

nonisolated struct NowView: Codable, Hashable, Sendable {
    nonisolated struct PlanRow: Codable, Hashable, Identifiable, Sendable {
        var item: QueueItem
        var done: Bool
        var id: String { item.id }
    }

    nonisolated struct Away: Codable, Hashable, Sendable {
        var since: String
        var expired: Int
        var handedToYou: Int
        var becameDue: Int
    }

    nonisolated struct HiddenAreaSummary: Codable, Hashable, Identifiable, Sendable {
        var area: String
        var count: Int
        var oldestSince: String
        var id: String { area }
    }

    var date: String
    var area: String?
    var areaHidden: Bool? = nil
    var areaDefaultHidden: Bool? = nil
    var areaUserHidden: Bool? = nil
    /// Active tasks in the narrowed area not shown on Now (with others, waiting, snoozed, resting).
    /// Optional so snapshots and servers older than PR #47 still decode.
    var areaOtherCount: Int? = nil
    var areas: [String]
    var hiddenByDefault: [String]? = nil
    var hiddenAreas: [HiddenAreaSummary]? = nil
    var plan: [PlanRow]
    var newItems: [QueueItem]
    var also: [QueueItem]
    var moreCount: Int
    var urgent: [QueueItem]
    var enoughUntil: String?
    var waitingCount: Int
    var restingCount: Int
    var away: Away?

    var otherCountInArea: Int { areaOtherCount ?? 0 }
}

struct Me: Codable {
    struct User: Codable, Hashable {
        var id: String
        var name: String
    }

    var user: User?
    var agent: String?
    var canWrite: Bool
    var household: [User]
    /// Agents someone holds a token for, offered when handing off. Missing from servers older than the app.
    var agents: [String]?
    /// Calendar dates are days in this zone. Missing from servers older than the app.
    var timezone: String?
}

struct TaskList: Codable {
    var tasks: [TaskItem]

    // Both saved and fallback results need client-side state/area filtering.
    func matching(state: String?, area: String?) -> [TaskItem] {
        tasks.filter { task in
            (state.map { task.matches(state: $0) } ?? true) && task.matches(area: area)
        }
    }
}

struct ChangePage: Codable {
    var cursor: String
    var events: [Event]

    struct Event: Codable {
        struct Task: Codable {
            var id: String
        }

        var seq: Int
        var task: Task?
    }
}

struct APIErrorBody: Codable {
    var error: String
    var message: String
}
