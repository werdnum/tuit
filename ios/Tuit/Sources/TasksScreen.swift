import SwiftUI

/// Everything you can see — regardless of whose turn it is, snooze, or resting — filterable by
/// state, on/off area chips (with hidden-by-default areas tucked into More), and search text,
/// paged 50 at a time.
struct TasksScreen: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @State private var result: BrowseView?
    @State private var error: String?
    @State private var loaded = false
    @State private var limit = TasksScreen.pageSize

    static let pageSize = 50

    private var trimmedQuery: String { navigation.tasksQuery.trimmed }

    /// Explicit state persists across area switches and search; a fresh search without an explicit
    /// state spans all states (including closed), while browsing defaults to active.
    private var effectiveState: BrowseState {
        navigation.tasksExplicitState ?? (trimmedQuery.isEmpty ? .active : .all)
    }

    private var areaFilter: BrowseAreaFilter { navigation.tasksAreaFilter }
    private var singleArea: String? { areaFilter.singleExplicitArea }
    private var hiddenSet: Set<String> { Set(result?.hiddenByDefault ?? []) }

    private var namedAreas: [String] {
        var set = Set(result?.areas ?? [])
        switch areaFilter {
        case .only(let areas):
            for a in areas where a != "none" { set.insert(a) }
        case .delta(let include, let exclude):
            for a in include where a != "none" { set.insert(a) }
            for a in exclude where a != "none" { set.insert(a) }
        }
        return set.sorted()
    }

    private var showNoAreaChip: Bool {
        if result?.hasNoArea == true { return true }
        switch areaFilter {
        case .only(let areas): return areas.contains("none")
        case .delta(_, let exclude): return exclude.contains("none")
        }
    }

    private var selectedAreas: Set<String> {
        areaFilter.selectedAreas(allAreas: namedAreas, hasNoArea: showNoAreaChip, hiddenByDefault: hiddenSet)
    }

    private var visibleAreas: [String] { namedAreas.filter { !hiddenSet.contains($0) } }
    private var moreAreas: [String] { namedAreas.filter { hiddenSet.contains($0) } }

    private var showAreaChips: Bool {
        !namedAreas.isEmpty || showNoAreaChip
    }

    private var inSuffix: String {
        if let area = singleArea {
            return " in \(areaDisplayName(area))"
        }
        if case .delta(let include, let exclude) = areaFilter, include.isEmpty, !exclude.isEmpty {
            let names = exclude.sorted().map { areaDisplayName($0) }.joined(separator: ", ")
            return " (except \(names))"
        }
        return ""
    }

    private var sectionHeader: String {
        guard let result, !result.items.isEmpty else { return "" }
        if !trimmedQuery.isEmpty {
            return "\(result.total) found\(inSuffix)"
        }
        return "\(result.total) \(result.total == 1 ? "task" : "tasks")\(inSuffix)"
    }

    private var emptyMessage: String {
        if !trimmedQuery.isEmpty {
            return "Nothing matches \"\(trimmedQuery)\"."
        }
        let word = effectiveState.emptyWord
        return "No\(word.isEmpty ? "" : " \(word)") tasks\(inSuffix)."
    }

    private var filterKey: String {
        "\(navigation.tasksExplicitState?.rawValue ?? "")|\(areaFilter.cacheKey)|\(navigation.tasksQuery)|\(navigation.tasksBrowseTick)"
    }

    var body: some View {
        @Bindable var navigation = navigation
        let items = result?.items ?? []
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    StateChips(selected: effectiveState) { state in
                        navigation.tasksExplicitState = state
                    }
                    if showAreaChips {
                        BrowseAreaChips(
                            visibleAreas: visibleAreas,
                            moreAreas: moreAreas,
                            hasNoArea: showNoAreaChip,
                            selected: selectedAreas,
                            isDefault: areaFilter.isDefault,
                            onToggle: { target in
                                navigation.tasksAreaFilter = areaFilter.toggling(
                                    target,
                                    hiddenByDefault: hiddenSet,
                                    allAreas: namedAreas,
                                    hasNoArea: showNoAreaChip
                                )
                            },
                            onOnly: { target in
                                navigation.tasksAreaFilter = .only([target])
                            },
                            onReset: {
                                navigation.tasksAreaFilter = .default
                            }
                        )
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            .listRowBackground(Color.clear)

            Section {
                if loaded, items.isEmpty {
                    if selectedAreas.isEmpty, !areaFilter.isDefault {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No areas selected.").foregroundStyle(.secondary)
                            Button("Reset areas") {
                                navigation.tasksAreaFilter = .default
                            }
                            .accessibilityIdentifier("tasks-reset-areas")
                        }
                        .padding(.vertical, 2)
                    } else {
                        Text(emptyMessage).foregroundStyle(.secondary)
                    }
                }
                ForEach(items) { item in
                    NavigationLink(value: item.task.id) {
                        BrowseTaskRow(item: item, showArea: singleArea == nil)
                    }
                    .contextMenu { TaskShareButton(task: item.task) }
                }
                if let moreCount = result?.moreCount, moreCount > 0 {
                    Button("Show \(min(moreCount, Self.pageSize)) more (\(moreCount) left)") {
                        Task { await more() }
                    }
                    .accessibilityIdentifier("tasks-show-more")
                }
            } header: {
                if !sectionHeader.isEmpty {
                    Text(sectionHeader)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(singleArea.map { "Tasks · \(areaDisplayName($0))" } ?? "Tasks")
        .safeAreaInset(edge: .top) { OfflineBanner() }
        .searchable(
            text: $navigation.tasksQuery,
            prompt: singleArea.map { "Search in \(areaDisplayName($0))…" } ?? "Titles, briefs, notes…"
        )
        .task(id: filterKey) {
            limit = Self.pageSize
            // Debounce typing; a newer keystroke cancels this task.
            if !navigation.tasksQuery.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            await load()
        }
        .refreshable { await load() }
        .onChange(of: session.changeTick) { Task { await load() } }
        .errorBanner($error)
        .navigationDestination(for: String.self) { id in TaskDetailScreen(taskId: id) }
    }

    private func buildQuery() -> [String: String] {
        var q: [String: String] = [:]
        if !trimmedQuery.isEmpty { q["q"] = trimmedQuery }
        if let explicit = navigation.tasksExplicitState { q["state"] = explicit.rawValue }
        for (k, v) in areaFilter.queryParams() { q[k] = v }
        if limit != Self.pageSize { q["limit"] = String(limit) }
        return q
    }

    private func load() async {
        guard let api = session.api else { return }
        let query = buildQuery()
        if let data = session.offlineStore?.cached("/browse", query: query),
           let cached = try? API.decoder.decode(BrowseView.self, from: data) {
            result = cached
            loaded = true
        }
        do {
            result = try await api.get("/browse", query: query)
            error = nil
            loaded = true
        } catch APIError.notFound {
            // Older server without GET /api/browse: fall back to GET /api/tasks.
            await loadFallback(api: api)
        } catch is CancellationError {
            return
        } catch {
            self.error = session.handle(error)
        }
    }

    private func loadFallback(api: API) async {
        var q: [String: String] = ["state": effectiveState.rawValue]
        if !trimmedQuery.isEmpty { q["q"] = trimmedQuery }
        if let area = singleArea { q["area"] = area }
        do {
            let list: TaskList = try await api.get("/tasks", query: q)
            let hidden = hiddenSet
            let matched = list.tasks.filter {
                $0.matches(state: effectiveState.rawValue) && areaFilter.matches(area: $0.area, hiddenByDefault: hidden)
            }
            let ordered = matched.sorted { a, b in
                if a.isClosed != b.isClosed { return !a.isClosed }
                if a.isClosed { return (a.closedAt ?? a.updatedAt) > (b.closedAt ?? b.updatedAt) }
                return a.createdAt < b.createdAt
            }
            let page = ordered.prefix(limit).map { BrowseItem(task: $0, status: nil) }
            let areas: [String]
            let hasNoArea: Bool
            if let prior = result, !areaFilter.isDefault || !trimmedQuery.isEmpty {
                areas = prior.areas
                hasNoArea = prior.hasNoArea
            } else {
                areas = Array(Set(matched.compactMap(\.area))).sorted()
                hasNoArea = matched.contains { $0.area == nil }
            }
            let selected = areaFilter.selectedAreas(allAreas: areas, hasNoArea: hasNoArea, hiddenByDefault: hidden).sorted()
            result = BrowseView(
                state: effectiveState.rawValue,
                area: singleArea,
                q: trimmedQuery,
                items: Array(page),
                total: ordered.count,
                moreCount: max(0, ordered.count - page.count),
                areas: areas,
                hasNoArea: hasNoArea,
                hiddenByDefault: Array(hidden).sorted(),
                selectedAreas: selected,
                isDefaultAreas: areaFilter.isDefault
            )
            error = nil
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            self.error = session.handle(error)
        }
    }

    private func more() async {
        limit += Self.pageSize
        await load()
    }
}

struct StateChips: View {
    let selected: BrowseState
    let onSelect: (BrowseState) -> Void

    private var chips: [BrowseState] {
        BrowseState.standardChips.contains(selected)
            ? BrowseState.standardChips
            : BrowseState.standardChips + [selected]
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips) { state in
                    let on = selected == state
                    Button { onSelect(state) } label: {
                        Text(state.label)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                            .foregroundStyle(on ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("state-chip-\(state.rawValue)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.horizontal, 20)
        }
    }
}

struct BrowseAreaChips: View {
    let visibleAreas: [String]
    let moreAreas: [String]
    let hasNoArea: Bool
    let selected: Set<String>
    let isDefault: Bool
    let onToggle: (String) -> Void
    let onOnly: (String) -> Void
    let onReset: () -> Void

    private var activeMoreCount: Int {
        moreAreas.filter { selected.contains($0) }.count
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleAreas, id: \.self) { a in
                    chip("#\(a)", on: selected.contains(a), id: "area-chip-\(a)") {
                        onToggle(a)
                    }
                    .contextMenu {
                        Button("Only #\(a)") { onOnly(a) }
                    }
                }
                if hasNoArea {
                    chip("No area", on: selected.contains("none"), id: "area-chip-none") {
                        onToggle("none")
                    }
                    .contextMenu {
                        Button("Only No area") { onOnly("none") }
                    }
                }
                if !moreAreas.isEmpty {
                    Menu {
                        ForEach(moreAreas, id: \.self) { a in
                            let on = selected.contains(a)
                            Button {
                                onToggle(a)
                            } label: {
                                if on {
                                    Label("#\(a)", systemImage: "checkmark")
                                } else {
                                    Text("#\(a)")
                                }
                            }
                            .accessibilityIdentifier("area-more-\(a)")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(activeMoreCount > 0 ? "More (\(activeMoreCount))" : "More")
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(activeMoreCount > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                        .foregroundStyle(activeMoreCount > 0 ? .white : .primary)
                    }
                    .accessibilityIdentifier("area-chip-more")
                }
                if !isDefault {
                    Button("Reset") { onReset() }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("area-chip-reset")
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func chip(_ label: String, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                .foregroundStyle(on ? .white : .secondary)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct BrowseTaskRow: View {
    @Environment(Session.self) private var session
    let item: BrowseItem
    var showArea = true

    private var task: TaskItem { item.task }
    private var status: TaskStatus? { item.status }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(iconTint)
                .imageScale(.medium)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if status?.pinned == true {
                        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.orange)
                    }
                    if task.isPrivate {
                        Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(task.title)
                        .foregroundStyle(task.isClosed ? .secondary : .primary)
                }
                if let parentTitle = task.parentTitle {
                    Text("Part of \(parentTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if showArea, let area = task.area {
                        Text("#\(area)").fontWeight(.medium).foregroundStyle(.tint)
                    }
                    Text(detail)
                        .foregroundStyle(isUrgent ? .red : .secondary)
                        .lineLimit(2)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    private var isUrgent: Bool {
        !task.isClosed && status?.urgent != nil
    }

    private var icon: String {
        if task.isClosed {
            switch task.state {
            case "done": return "checkmark.circle.fill"
            case "expired": return "xmark.circle"
            case "shelved": return "archivebox"
            default: return "checkmark.circle"
            }
        }
        if isUrgent { return "exclamationmark.circle" }
        if task.recurrence != nil { return "arrow.triangle.2.circlepath" }
        if task.state == "waiting" { return "hourglass" }
        return "circle"
    }

    private var iconTint: Color {
        if task.isClosed { return task.state == "done" ? .green : .secondary }
        if isUrgent { return .red }
        if status?.routine?.stale == true && status?.available == true { return .orange }
        return .secondary
    }

    private var detail: String {
        if task.isClosed {
            let closedWhen = task.closedAt.map { "\(task.state) \(Fmt.ago($0))" } ?? task.state
            return [closedWhen, task.closeReason].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let who = session.actorName(task.nextActor)
        let statusLine = activeStatusText
        if !statusLine.isEmpty {
            return "\(statusLine) · next: \(who)"
        }
        if !task.nextAction.isEmpty {
            return "next: \(who) — \(task.nextAction)"
        }
        return "next: \(who)"
    }

    private var activeStatusText: String {
        if let urgent = status?.urgent, !urgent.isEmpty { return urgent }
        if let label = status?.label, !label.isEmpty { return label }
        if let held = status?.held, !held.isEmpty { return held }
        if let claim = task.claim { return "claimed by agent:\(claim.agent)" }
        if let snoozed = status?.snoozedUntil { return "snoozed until \(Fmt.when(snoozed))" }
        if status == nil, let w = task.waiting {
            return w.for.isEmpty ? "waiting" : "waiting for \(w.for)"
        }
        return ""
    }
}
