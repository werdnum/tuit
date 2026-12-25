import SwiftUI

@Observable
final class NowScreenModel {
    var now: NowView?
    var area: String?
    var error: String?
    var busy = false
    /// How many of "everything else" to ask for; grows a page at a time.
    var limit = NowScreen.pageSize
    private var loadGeneration = 0

    @discardableResult
    func selectArea(
        _ selected: String?,
        offlineStore: OfflineStore?,
        navigation: AppNavigation? = nil
    ) -> Bool {
        if offlineStore?.offline == true,
           offlineStore?.cached("/now", query: selected.map { ["area": $0] } ?? [:]) == nil {
            error = "This area's Now view hasn't been saved yet. Use Tasks to browse saved tasks offline."
            if let navigation, navigation.nowArea != area {
                navigation.nowArea = area
            }
            return false
        }
        guard area != selected || navigation?.nowArea != selected else {
            return false
        }
        area = selected
        if let navigation, navigation.nowArea != selected {
            navigation.nowArea = selected
        }
        limit = NowScreen.pageSize
        return true
    }

    func load(
        api: API?,
        offlineStore: OfflineStore?,
        publishNow: (NowView) -> Void,
        handleError: (Error) -> String
    ) async {
        loadGeneration += 1
        let generation = loadGeneration
        guard let api else {
            busy = false
            return
        }
        let firstPage = area.map { ["area": $0] } ?? [:]
        // Offline, only the first page is saved; asking for more would miss it.
        let expanded = limit != NowScreen.pageSize && offlineStore?.offline != true
        // A saved first page would collapse an expanded list while it reloads, so keep what's shown.
        if !expanded, let data = offlineStore?.cached("/now", query: firstPage) {
            now = try? API.decoder.decode(NowView.self, from: data)
        } else if now?.area != area {
            now = nil
        }
        busy = true
        defer {
            if generation == loadGeneration {
                busy = false
            }
        }
        do {
            var query = firstPage
            if expanded { query["limit"] = String(limit) }
            let loaded: NowView = try await api.get("/now", query: query)
            guard generation == loadGeneration else { return }
            now = loaded
            publishNow(loaded)
            error = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadGeneration else { return }
            self.error = handleError(error)
        }
    }

    func more(
        api: API?,
        offlineStore: OfflineStore?,
        publishNow: (NowView) -> Void,
        handleError: (Error) -> String
    ) async {
        limit += NowScreen.pageSize
        await load(api: api, offlineStore: offlineStore, publishNow: publishNow, handleError: handleError)
    }
}

/// Today's short list, anything urgent, what's new since the list was made, and then everything
/// else, 50 at a time. Finishing an item leaves it ticked in place; nothing slides in to replace it.
struct NowScreen: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @State private var model = NowScreenModel()

    static let pageSize = 50

    private var areaBinding: Binding<String?> {
        Binding(
            get: { model.area },
            set: { selected in
                if model.selectArea(selected, offlineStore: session.offlineStore, navigation: navigation) {
                    Task { await load() }
                }
            }
        )
    }

    var body: some View {
        @Bindable var model = model
        List {
            Section {
                CaptureField(area: model.area) { await load() }
            }
            if let now = model.now {
                content(now)
            } else if model.busy {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(model.area.map { "Now · \(areaDisplayName($0))" } ?? "Now")
        .toolbar { toolbar }
        .safeAreaInset(edge: .top) { OfflineBanner() }
        .refreshable { await load() }
        .errorBanner($model.error)
        .task {
            if let linkedArea = navigation.nowArea, model.area != linkedArea {
                model.area = linkedArea
                model.limit = Self.pageSize
            }
            await load()
        }
        .onChange(of: navigation.nowArea) { _, linkedArea in
            guard model.area != linkedArea else { return }
            if model.selectArea(linkedArea, offlineStore: session.offlineStore, navigation: navigation) {
                Task { await load() }
            }
        }
        .onChange(of: session.changeTick) { Task { await load() } }
        .navigationDestination(for: String.self) { id in TaskDetailScreen(taskId: id) }
    }

    @ViewBuilder
    private func content(_ now: NowView) -> some View {
        if let away = now.away {
            Section {
                Label {
                    Text("Welcome back. Since \(Fmt.ago(away.since)): \(away.expired) expired, \(away.handedToYou) handed to you, \(away.becameDue) came due.")
                } icon: { Image(systemName: "hand.wave") }
                .font(.callout)
            }
        }
        if !now.areas.isEmpty || model.area != nil {
            let hidden = Set((now.hiddenByDefault ?? []) + (now.areaHidden == true ? [now.area].compactMap { $0 } : []))
            Section {
                AreaChips(areas: now.areas, hiddenAreas: hidden, selected: areaBinding)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            .listRowBackground(Color.clear)
        }
        if !now.urgent.isEmpty {
            Section("Urgent") {
                ForEach(now.urgent) { item in row(item) }
            }
        }
        let nothing = now.enoughUntil == nil
            && now.plan.isEmpty && now.urgent.isEmpty && now.newItems.isEmpty && now.also.isEmpty
        if let until = now.enoughUntil {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Enough for now").font(.headline)
                    Text("Your list is resting until \(Fmt.when(until)). Urgent things still show.")
                        .font(.callout).foregroundStyle(.secondary)
                    if now.restingCount > 0 {
                        Button("Show my list anyway (\(now.restingCount))") { Task { await enough(false) } }
                            .disabled(session.offlineStore?.offline == true)
                    }
                }
                .padding(.vertical, 4)
            }
            if let area = now.area {
                browseAreaSection(area: area, otherCount: now.otherCountInArea)
            }
        } else {
            Section {
                if nothing {
                    if let area = now.area {
                        let name = areaDisplayName(area)
                        let otherCount = now.otherCountInArea
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Nothing in \(name) needs you right now.")
                                .foregroundStyle(.secondary)
                            if otherCount > 0 {
                                Text("\(otherCount) other active \(otherCount == 1 ? "task" : "tasks") in \(name) (with others, waiting or resting).")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                navigation.browseTasks(area: area)
                            } label: {
                                HStack(spacing: 4) {
                                    Text("Browse all in \(name)")
                                    Image(systemName: "arrow.right")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .accessibilityIdentifier("browse-area-button")
                        }
                        .padding(.vertical, 4)
                    } else {
                        Text("Nothing needs you right now.")
                            .foregroundStyle(.secondary)
                    }
                } else if now.plan.isEmpty {
                    Text("Nothing else today.")
                        .foregroundStyle(.secondary)
                }
                ForEach(now.plan) { row in self.row(row.item, done: row.done) }
            } header: {
                Text("Today")
            } footer: {
                if now.waitingCount > 0 {
                    Text("\(now.waitingCount) waiting on something else.")
                }
            }
            if !now.newItems.isEmpty {
                Section("New since this morning") {
                    ForEach(now.newItems) { item in row(item) }
                }
            }
            if !now.also.isEmpty {
                Section(alsoHeading(now)) {
                    ForEach(now.also) { item in row(item) }
                    if now.moreCount > 0 {
                        Button("Show \(min(now.moreCount, Self.pageSize)) more (\(now.moreCount) left)") {
                            Task { await more() }
                        }
                        .disabled(session.offlineStore?.offline == true)
                    }
                }
            }
            if let area = now.area, !nothing {
                browseAreaSection(area: area, otherCount: now.otherCountInArea)
            }
        }
    }

    @ViewBuilder
    private func browseAreaSection(area: String, otherCount: Int) -> some View {
        let name = areaDisplayName(area)
        Section {
            Button {
                navigation.browseTasks(area: area)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Browse all in \(name)")
                            .foregroundStyle(.tint)
                        if otherCount > 0 {
                            Text("\(otherCount) more with others, waiting or resting")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "arrow.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            .accessibilityIdentifier("browse-area-button")
        }
    }

    private func alsoHeading(_ now: NowView) -> String {
        let later = !now.plan.isEmpty || !now.newItems.isEmpty
        guard let area = now.area else { return later ? "Everything else" : "Everything" }
        let name = areaDisplayName(area)
        return later ? "Also in \(name)" : "In \(name)"
    }

    private func row(_ item: QueueItem, done: Bool = false) -> some View {
        Group {
            if !done, let q = item.task.question {
                VStack(alignment: .leading, spacing: 8) {
                    NavigationLink(value: item.task.id) {
                        TaskRow(item: item, done: done)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(q.options) { opt in
                                Button(opt.label) {
                                    Task { await act(item) { api in
                                        let _: TaskView = try await api.post(
                                            "/tasks/\(item.task.id)/answer",
                                            AnswerQuestionBody(answer: opt.label, expectedRevision: item.task.revision)
                                        )
                                    } }
                                }
                                .buttonStyle(.bordered)
                                .tint(opt.recommended == true ? .accentColor : .secondary)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            } else {
                NavigationLink(value: item.task.id) {
                    TaskRow(item: item, done: done)
                }
            }
        }
        .contextMenu { TaskShareButton(task: item.task) }
        .swipeActions(edge: .leading) {
            // A task with open parts is closed from its own screen, which asks about them.
            if !done && item.task.openPartCount == 0 {
                Button { Task { await act(item) { api in
                    let _: TaskView = try await api.post("/tasks/\(item.task.id)/complete", CompleteBody(expectedRevision: item.task.revision))
                } } } label: { Label("Done", systemImage: "checkmark") }
                .tint(.green)
            }
        }
        .swipeActions(edge: .trailing) {
            Button { Task { await act(item) { api in
                let _: TaskView = try await api.post("/tasks/\(item.task.id)/snooze", SnoozeBody(until: "tomorrow"))
            } } } label: { Label("Tomorrow", systemImage: "moon.zzz") }
            .tint(.indigo)
            Button { Task { await act(item) { api in
                let _: TaskView = try await api.post("/tasks/\(item.task.id)/pin", PinBody(pinned: !item.pinned))
            } } } label: { Label(item.pinned ? "Unpin" : "Pin", systemImage: item.pinned ? "pin.slash" : "pin") }
            .tint(.orange)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                if model.now?.enoughUntil == nil {
                    Button { Task { await enough(true) } } label: {
                        Label("Enough for now", systemImage: "cup.and.saucer")
                    }
                } else {
                    Button { Task { await enough(false) } } label: {
                        Label("Back to my list", systemImage: "list.bullet")
                    }
                }
                if let currentArea = model.now?.area, currentArea != "none" {
                    let isHidden = model.now?.areaHidden == true
                    Button {
                        Task { await setAreaHidden(currentArea, hidden: !isHidden) }
                    } label: {
                        Label(
                            isHidden ? "Show #\(currentArea) by default for me" : "Hide #\(currentArea) by default for me",
                            systemImage: isHidden ? "eye" : "eye.slash"
                        )
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .disabled(session.offlineStore?.offline == true)
        }
    }

    private func load() async {
        await model.load(
            api: session.api,
            offlineStore: session.offlineStore,
            publishNow: { session.publishNow($0) },
            handleError: { session.handle($0) }
        )
    }

    private func act(_ item: QueueItem, _ fn: (API) async throws -> Void) async {
        guard let api = session.api else { return }
        do {
            try await fn(api)
        } catch APIError.queued {
            model.error = nil
        } catch {
            model.error = session.handle(error)
        }
        await load()
    }

    private func enough(_ on: Bool) async {
        guard let api = session.api else { return }
        do {
            let _: NowView = try await api.post("/now/enough", EnoughBody(on: on))
        } catch { model.error = session.handle(error) }
        await load()
    }

    private func setAreaHidden(_ target: String, hidden: Bool) async {
        guard let api = session.api else { return }
        do {
            let reply: AreaSettingReply = try await api.patch(
                "/areas/\(target)",
                SetAreaBody(hiddenByDefault: hidden, scope: "user")
            )
            try? session.offlineStore?.recordAreaSetting(reply.area)
            session.bumpChangeTick()
        } catch { model.error = session.handle(error) }
        await load()
    }

    private func more() async {
        await model.more(
            api: session.api,
            offlineStore: session.offlineStore,
            publishNow: { session.publishNow($0) },
            handleError: { session.handle($0) }
        )
    }
}

struct TaskRow: View {
    @Environment(Session.self) private var session
    let item: QueueItem
    var done = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : icon)
                .foregroundStyle(done ? .green : tint)
                .imageScale(.medium)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if item.pinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.orange) }
                    if item.task.isPrivate { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary) }
                    Text(item.task.title)
                        .strikethrough(done)
                        .foregroundStyle(done ? .secondary : .primary)
                }
                if let parentTitle = item.task.parentTitle {
                    Text("Part of \(parentTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !item.task.nextAction.isEmpty, !done {
                    Text(item.task.nextAction).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let area = item.task.area {
                        Text("#\(area)").font(.caption.weight(.medium)).foregroundStyle(.tint)
                    }
                    if !item.why.isEmpty {
                        Text(item.why).font(.caption).foregroundStyle(item.urgent ? .red : .secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        if item.urgent { return "exclamationmark.circle" }
        if item.task.question != nil { return "questionmark.circle" }
        if item.task.recurrence != nil { return "arrow.triangle.2.circlepath" }
        if item.task.state == "waiting" { return "hourglass" }
        return "circle"
    }

    private var tint: Color {
        if item.urgent { return .red }
        if item.task.question != nil { return .accentColor }
        if item.stale { return .orange }
        return .secondary
    }
}

struct AreaChips: View {
    let areas: [String]
    let hiddenAreas: Set<String>
    @Binding var selected: String?

    private var allNamed: [String] {
        var set = Set(areas)
        if let selected, selected != "none" { set.insert(selected) }
        return set.sorted()
    }

    private var visibleAreas: [String] { allNamed.filter { !hiddenAreas.contains($0) } }
    private var moreAreas: [String] { allNamed.filter { hiddenAreas.contains($0) } }
    private var activeMoreArea: String? {
        guard let selected, hiddenAreas.contains(selected) else { return nil }
        return selected
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", on: selected == nil) { selected = nil }
                ForEach(visibleAreas, id: \.self) { a in
                    chip("#\(a)", on: selected == a) { selected = selected == a ? nil : a }
                }
                if selected == "none" {
                    chip("no area", on: true) { selected = nil }
                }
                if !moreAreas.isEmpty {
                    Menu {
                        ForEach(moreAreas, id: \.self) { a in
                            let on = selected == a
                            Button {
                                selected = on ? nil : a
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
                            Text(activeMoreArea.map { "More · #\($0)" } ?? "More")
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(activeMoreArea != nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                        .foregroundStyle(activeMoreArea != nil ? .white : .primary)
                    }
                    .accessibilityIdentifier("area-chip-more")
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func chip(_ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                .foregroundStyle(on ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

/// Title-only capture. A leading or trailing #word files it under that area; when Now is
/// narrowed to an area, captures go there unless they name another.
struct CaptureField: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    var area: String?
    var onAdded: () async -> Void
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Capture something…", text: $text)
                    .accessibilityIdentifier("capture-field")
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit { Task { await add() } }
                    .disabled(sending)
                if sending {
                    ProgressView()
                } else if !text.isEmpty {
                    Button { Task { await add() } } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: navigation.captureFocusTick) { _, tick in
            if tick > 0 { focused = true }
        }
    }

    static func resolvedTitle(for raw: String, area: String?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let area, area != "none", !namesArea(trimmed) {
            return "\(trimmed) #\(area)"
        }
        return trimmed
    }

    @discardableResult
    static func submit(
        rawText: String,
        area: String?,
        api: API?,
        handleError: (Error) -> String,
        onAccepted: () -> Void = {},
        onAdded: () async -> Void = {}
    ) async -> (sent: Bool, error: String?) {
        guard let title = resolvedTitle(for: rawText, area: area), let api else {
            return (false, nil)
        }
        do {
            let _: TaskView = try await api.post("/tasks", CaptureBody(title: title))
            onAccepted()
            await onAdded()
            return (true, nil)
        } catch APIError.queued {
            onAccepted()
            await onAdded()
            return (true, nil)
        } catch {
            return (false, handleError(error))
        }
    }

    private func add() async {
        guard Self.resolvedTitle(for: text, area: area) != nil, session.api != nil else { return }
        sending = true
        defer { sending = false }
        let outcome = await Self.submit(
            rawText: text,
            area: area,
            api: session.api,
            handleError: { session.handle($0) },
            onAccepted: {
                text = ""
                error = nil
            },
            onAdded: onAdded
        )
        if let err = outcome.error {
            error = err
        }
    }
}

/// Whether the server will file this capture under an area itself: a single #word at the start
/// or end, as in `splitAreaTag` (src/domain/types.ts). "#3" or "#none" don't count, nor does a
/// tag in the middle.
func namesArea(_ title: String) -> Bool {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let tag = "#([a-z0-9][a-z0-9_-]{0,39})"
    for pattern in ["^\(tag)\\s+\\S", "\\S\\s+\(tag)$"] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 1), in: t)
        else { continue }
        let word = t[r].lowercased()
        if word != "none", !word.allSatisfy(\.isNumber) { return true }
    }
    return false
}
