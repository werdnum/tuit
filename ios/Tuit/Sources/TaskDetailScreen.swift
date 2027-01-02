import SwiftUI

/// View-state controller for `TaskDetailScreen`: shows a saved snapshot while loading,
/// clears cached detail/history/controls if the server withdraws access (403/404), and
/// preserves cached reads across temporary network outages.
@Observable
final class TaskDetailScreenModel {
    var view: TaskView?
    var error: String?
    var accessDenied = false
    var sheet: TaskDetailScreen.Sheet?
    var confirmClose: String?
    var confirmDone = false
    private var activeTaskId: String?
    private var loadGeneration = 0

    func load(taskId: String, session: Session) async {
        // The id a capture was opened with here gives way to the server's once it syncs.
        let sameCapture = view?.task.id == taskId || view?.task.id == session.offlineStore?.resolve(id: taskId)
        if activeTaskId != taskId && !(activeTaskId == nil && sameCapture) {
            clearTaskPresentation()
            error = nil
            accessDenied = false
        } else if let shown = view?.task.id, shown != taskId, shown != session.offlineStore?.resolve(id: taskId) {
            clearTaskPresentation()
            error = nil
            accessDenied = false
        }
        activeTaskId = taskId
        loadGeneration += 1
        let generation = loadGeneration
        guard let api = session.api else {
            if !session.isSignedIn { clearTaskPresentation() }
            return
        }
        let hadCache = session.offlineStore?.cached("/tasks/\(taskId)") != nil
        if let data = session.offlineStore?.cached("/tasks/\(taskId)") {
            view = try? API.decoder.decode(TaskView.self, from: data)
        }
        do {
            let loaded: TaskView = try await api.get("/tasks/\(taskId)")
            guard generation == loadGeneration, activeTaskId == taskId else { return }
            view = loaded
            error = nil
            accessDenied = false
        } catch is CancellationError {
            return
        } catch let err {
            guard generation == loadGeneration, activeTaskId == taskId else { return }
            let message = session.handle(err)
            let withdrewAccess: Bool
            switch err {
            case APIError.notFound, APIError.unauthenticated:
                withdrewAccess = true
            case APIError.server:
                withdrewAccess = (hadCache || view != nil) && session.offlineStore?.cached("/tasks/\(taskId)") == nil
            default:
                withdrewAccess = false
            }
            if withdrewAccess {
                clearTaskPresentation()
                accessDenied = true
            }
            self.error = message
        }
    }

    func mutate(
        taskId: String,
        session: Session,
        _ fn: (API, TaskItem) async throws -> TaskView
    ) async {
        guard let api = session.api, let task = view?.task else { return }
        do {
            _ = try await fn(api, task)
            error = nil
        } catch APIError.queued, APIError.needsChoice {
            error = nil
        } catch let err {
            guard handleMutationError(err, taskId: taskId, session: session) else { return }
        }
        await load(taskId: taskId, session: session)
    }

    func completePart(_ part: TaskItem, taskId: String, session: Session) async {
        guard let api = session.api else { return }
        do {
            let _: TaskView = try await api.post(
                "/tasks/\(part.id)/complete",
                CompleteBody(expectedRevision: part.revision)
            )
            error = nil
        } catch APIError.queued {
            error = nil
        } catch let err {
            guard handleMutationError(err, taskId: taskId, session: session) else { return }
        }
        await load(taskId: taskId, session: session)
    }

    private func handleMutationError(_ err: Error, taskId: String, session: Session) -> Bool {
        let hadView = view != nil
        let message = session.handle(err)
        self.error = message
        let withdrewAccess: Bool
        switch err {
        case APIError.unauthenticated:
            withdrewAccess = true
        case APIError.server:
            withdrewAccess = hadView && session.offlineStore?.cached("/tasks/\(taskId)") == nil
        default:
            withdrewAccess = false
        }
        if withdrewAccess {
            clearTaskPresentation()
            accessDenied = true
            return false
        }
        return true
    }

    private func clearTaskPresentation() {
        loadGeneration += 1
        view = nil
        sheet = nil
        confirmClose = nil
        confirmDone = false
    }
}

/// One task: the outcome, where things stand, whose turn it is, and its history. Every
/// change sends the revision it was shown at, so a concurrent edit surfaces as a conflict
/// instead of being overwritten.
struct TaskDetailScreen: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.openURL) private var openURL
    let taskId: String
    @State private var model = TaskDetailScreenModel()
    @State private var copiedText = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    enum Sheet: String, Identifiable {
        case note, handOff, askQuestion, answerOther, waiting, complete, edit, attach, addPart
        var id: String { rawValue }
    }

    var body: some View {
        @Bindable var model = model
        Group {
            if let view = model.view {
                content(view)
            } else if model.accessDenied {
                ContentUnavailableView("Task unavailable", systemImage: "lock.slash", description: Text(model.error ?? ""))
            } else if let error = model.error {
                ContentUnavailableView("Not saved on this phone", systemImage: "wifi.slash", description: Text(error))
            } else {
                ProgressView()
            }
        }
        .navigationTitle(model.view?.task.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { OfflineBanner() }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let view = model.view {
                    if !view.task.isClosed {
                        Button { model.sheet = .edit } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .accessibilityIdentifier("task-edit-button")
                    }
                    TaskCopyPlainTextButton(view: view, copied: copiedText) {
                        showCopiedFeedback()
                    }
                    TaskShareButton(task: view.task)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if copiedText {
                Label("Copied task as plain text", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.gradient, in: Capsule())
                    .shadow(radius: 6, y: 2)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("task-copied-toast")
            }
        }
        .animation(.default, value: copiedText)
        .onDisappear { copyFeedbackTask?.cancel() }
        .errorBanner(Binding(
            get: { model.view == nil ? nil : model.error },
            set: { model.error = $0 }
        ))
        .task(id: taskId) { await load() }
        .refreshable { await load() }
        .onChange(of: session.changeTick) { Task { await load() } }
        .sheet(item: $model.sheet) { which in
            if let task = model.view?.task {
                NavigationStack { sheetView(which, task) }
                    .presentationDetents(which == .edit ? [.large] : [.medium, .large])
            }
        }
        .confirmationDialog(
            model.confirmClose == "expired" ? "No longer relevant?" : "Shelve it?",
            isPresented: Binding(get: { model.confirmClose != nil }, set: { if !$0 { model.confirmClose = nil } }),
            titleVisibility: .visible
        ) {
            if let state = model.confirmClose {
                let verb = state == "expired" ? "No longer relevant" : "Shelve"
                if (model.view?.task.openPartCount ?? 0) > 0 {
                    Button("\(verb), parts too") { close(state, parts: "expire") }
                    Button("\(verb), keep parts as tasks") { close(state, parts: "detach") }
                } else {
                    Button(verb) { close(state, parts: nil) }
                }
            }
        } message: {
            Text(model.confirmClose == "expired"
                 ? "It closes without being done. Its notes are kept and you can still find it."
                 : "It goes cold but stays searchable. Reopen it any time.")
        }
        .confirmationDialog(
            "Its \(partsText(model.view?.task.openPartCount ?? 0))",
            isPresented: $model.confirmDone,
            titleVisibility: .visible
        ) {
            Button("Done too") { complete(parts: "done") }
            Button("Keep as separate tasks") { complete(parts: "detach") }
            Button("No longer relevant") { complete(parts: "expire") }
        }
    }

    @ViewBuilder
    private func content(_ v: TaskView) -> some View {
        let t = v.task
        List {
            ForEach(session.offlineStore?.pending(for: taskId).filter { $0.problem != nil } ?? []) { change in
                Section("Needs your choice") {
                    RefusedChangeView(change: change) { await load() }
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(t.title).font(.title2.weight(.semibold))
                    HStack(spacing: 8) {
                        if let area = t.area {
                            Button {
                                navigation.browseTasks(area: area)
                            } label: {
                                Text("#\(area)")
                                    .foregroundStyle(.tint)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.tint.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Browse all tasks in #\(area)")
                            .accessibilityIdentifier("task-area-badge")
                        }
                        if t.isPrivate { Label("Private", systemImage: "lock.fill").labelStyle(.titleAndIcon) }
                        if v.status.pinned { Label("Pinned", systemImage: "pin.fill").foregroundStyle(.orange) }
                    }
                    .font(.caption.weight(.medium))
                    if let urgent = v.status.urgent {
                        Label(urgent, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                    } else if !v.status.label.isEmpty {
                        Text(v.status.label).font(.callout).foregroundStyle(.secondary)
                    }
                    if t.isClosed {
                        Text("\(t.state.capitalized)\(t.closeReason.isEmpty ? "" : ": \(t.closeReason)")")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let held = v.status.held, !t.isClosed, held != "waiting" {
                        Text(held.prefix(1).uppercased() + held.dropFirst()).font(.caption).foregroundStyle(.secondary)
                    }
                    if let snoozed = v.status.snoozedUntil {
                        Text("Snoozed until \(Fmt.when(snoozed))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .textSelection(.enabled)
                if let parent = v.partOf {
                    NavigationLink(value: parent.id) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.turn.left.up")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            (Text("Part of ").foregroundStyle(.secondary)
                                + Text(parent.title).foregroundStyle(.primary))
                                .font(.callout)
                        }
                    }
                    .accessibilityIdentifier("task-part-of-link")
                }
            }

            if !t.isClosed, let q = t.question {
                Section {
                    SelectablePlainText(text: q.prompt, style: .body, weight: .semibold)
                    ForEach(q.options) { opt in
                        Button {
                            Task { await mutate { api, t in
                                try await api.post(
                                    "/tasks/\(t.id)/answer",
                                    AnswerQuestionBody(answer: opt.label, expectedRevision: t.revision)
                                )
                            } }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(opt.label).font(.body.weight(.semibold))
                                    if opt.recommended == true {
                                        Text("Recommended")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                                    }
                                }
                                if let desc = opt.description, !desc.isEmpty {
                                    Text(desc).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Button { model.sheet = .answerOther } label: {
                        Label("Other answer or add a note…", systemImage: "text.bubble")
                    }
                    .foregroundStyle(.secondary)
                } header: {
                    Text("Question")
                } footer: {
                    Text("Answering records your decision and sends this back to \(session.actorName(q.returnTo)).")
                }
            }

            Section("Next") {
                LabeledContent("Whose turn", value: session.actorName(t.nextActor).capitalizedFirst)
                if !t.nextAction.isEmpty {
                    SelectablePlainText(text: t.nextAction)
                }
                if let w = t.waiting {
                    LabeledContent("Waiting", value: waitingText(w))
                        .textSelection(.enabled)
                }
                if !t.doneMeans.isEmpty {
                    LabeledContent("Done means", value: t.doneMeans)
                        .textSelection(.enabled)
                }
            }

            partsSection(v)

            if !t.brief.isEmpty {
                Section("Brief") {
                    MarkdownView(t.brief)
                }
            }

            dates(t)

            actions(v)

            if !t.attachments.isEmpty || !t.isClosed {
                Section("Files") {
                    ForEach(t.attachments) { a in
                        Button {
                            if let url = URL(string: a.url) { openURL(url) }
                        } label: {
                            Label(a.title.isEmpty ? a.url : a.title, systemImage: "paperclip")
                        }
                        .swipeActions {
                            // A link that hasn't synced has nothing to remove yet.
                            if !PendingChange.isLocal(a.id) {
                                Button(role: .destructive) {
                                    Task { await mutate { api, t in try await api.delete("/tasks/\(t.id)/attachments/\(a.id)", RevisionBody(expectedRevision: t.revision)) } }
                                } label: { Label("Remove", systemImage: "trash") }
                            }
                        }
                    }
                    if !t.isClosed {
                        Button { model.sheet = .attach } label: { Label("Attach a link", systemImage: "link.badge.plus") }
                    }
                }
            }

            if let activity = v.activity, !activity.isEmpty {
                Section("History") {
                    ForEach(activity.reversed()) { entry in ActivityRow(entry: entry) }
                }
            }

            Section {
                LabeledContent("Owner", value: session.name(of: t.owner))
                LabeledContent("Created", value: Fmt.ago(t.createdAt))
            }
            .font(.footnote)
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private func partsSection(_ v: TaskView) -> some View {
        let t = v.task
        let parts = v.parts ?? []
        if t.parentId == nil, t.recurrence == nil, !parts.isEmpty || t.openPartCount > 0 {
            Section("Parts") {
                if parts.isEmpty, v.parts == nil, t.openPartCount > 0 {
                    Text("Connect to load \(partsText(t.openPartCount)).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(parts) { part in
                    NavigationLink(value: part.id) {
                        PartRow(part: part)
                    }
                    .accessibilityIdentifier("task-part-row-\(part.id)")
                    .contextMenu { TaskShareButton(task: part) }
                    .swipeActions(edge: .leading) {
                        if !part.isClosed {
                            Button {
                                Task { await completePart(part) }
                            } label: {
                                Label("Done", systemImage: "checkmark")
                            }
                            .tint(.green)
                        }
                    }
                }
                if !t.isClosed {
                    Button { model.sheet = .addPart } label: {
                        Label("Add a part", systemImage: "plus.circle")
                    }
                    .accessibilityIdentifier("task-add-part-button")
                }
            }
        }
    }

    private func completePart(_ part: TaskItem) async {
        await model.completePart(part, taskId: taskId, session: session)
    }

    @ViewBuilder
    private func dates(_ t: TaskItem) -> some View {
        let rows: [(String, Moment?)] = [
            ("Deadline", t.deadline), ("Aiming for", t.target),
            ("Available from", t.availableFrom), ("Expires", t.expires),
        ]
        let present = rows.filter { $0.1 != nil }
        if !present.isEmpty || t.recurrence != nil {
            Section("When") {
                ForEach(present, id: \.0) { row in
                    LabeledContent(row.0, value: Fmt.moment(row.1!))
                }
                if let r = t.recurrence {
                    LabeledContent(
                        r.mode == "since_done" ? "Time since done" : "Routine",
                        value: "every \(r.everyDays) days"
                    )
                    if let last = t.lastDoneAt {
                        LabeledContent("Last done", value: Fmt.ago(last))
                    }
                }
            }
        }
    }

    private func partsText(_ n: Int) -> String {
        n == 1 ? "1 open part" : "\(n) open parts"
    }

    private func complete(parts: String?) {
        Task { await mutate { api, t in try await api.post("/tasks/\(t.id)/complete", CompleteBody(expectedRevision: t.revision, openParts: parts)) } }
    }

    private func close(_ state: String, parts: String?) {
        Task { await mutate { api, t in try await api.post("/tasks/\(t.id)/close", CloseBody(state: state, expectedRevision: t.revision, openParts: parts)) } }
    }

    @ViewBuilder
    private func actions(_ v: TaskView) -> some View {
        let t = v.task
        if t.isClosed {
            Section {
                Button {
                    Task { await mutate { api, t in try await api.post("/tasks/\(t.id)/reopen", RevisionBody(expectedRevision: t.revision)) } }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.uturn.backward")
                        Text("Reopen")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                .textSelection(.enabled)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("task-reopen-button")
            }
        } else {
            Section {
                Button {
                    if t.openPartCount > 0 { model.confirmDone = true } else { complete(parts: nil) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                        Text(t.recurrence == nil ? "Done" : "Did it")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                .textSelection(.enabled)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("task-done-button")
            }

            Section {
                Button { model.sheet = .complete } label: {
                    ActionRowLabel(
                        title: t.recurrence == nil ? "Done earlier…" : "Did it earlier…",
                        subtitle: "Log a past completion date",
                        systemImage: "clock.arrow.circlepath",
                        tint: .accentColor
                    )
                }
                if t.recurrence != nil {
                    Button {
                        Task { await mutate { api, t in try await api.post("/tasks/\(t.id)/skip", RevisionBody(expectedRevision: t.revision)) } }
                    } label: {
                        ActionRowLabel(
                            title: "Skip this time",
                            subtitle: "Rest until the next cycle",
                            systemImage: "forward",
                            tint: .accentColor
                        )
                    }
                }
            }
            .listSectionSpacing(.compact)

            Section("Progress") {
                Button { model.sheet = .note } label: {
                    ActionRowLabel(
                        title: "Add a note",
                        subtitle: "Record progress or context",
                        systemImage: "square.and.pencil",
                        tint: .accentColor
                    )
                }
                Button { model.sheet = .handOff } label: {
                    ActionRowLabel(
                        title: "Hand off…",
                        subtitle: "Pass the next step to someone else",
                        systemImage: "arrow.right.circle",
                        tint: .blue
                    )
                }
                Button { model.sheet = .askQuestion } label: {
                    ActionRowLabel(
                        title: "Ask a question…",
                        subtitle: "Hand over a choice that returns on answer",
                        systemImage: "questionmark.bubble",
                        tint: .blue
                    )
                }
                if t.parentId == nil, t.recurrence == nil, (v.parts ?? []).isEmpty, t.openPartCount == 0 {
                    Button { model.sheet = .addPart } label: {
                        ActionRowLabel(
                            title: "Break into parts…",
                            subtitle: "Split into subtasks that show up on their own",
                            systemImage: "checklist",
                            tint: .accentColor
                        )
                    }
                    .accessibilityIdentifier("task-add-part-button")
                }
                if t.state == "waiting" {
                    Button {
                        Task { await mutate { api, t in try await api.post("/tasks/\(t.id)/checkpoint", CheckpointBody(note: "No longer waiting", state: "open", expectedRevision: t.revision)) } }
                    } label: {
                        ActionRowLabel(
                            title: "Stop waiting",
                            subtitle: "Move back to open",
                            systemImage: "hourglass.bottomhalf.filled",
                            tint: .orange
                        )
                    }
                } else {
                    Button { model.sheet = .waiting } label: {
                        ActionRowLabel(
                            title: "Waiting for…",
                            subtitle: "Pause until a reply or date",
                            systemImage: "hourglass",
                            tint: .orange
                        )
                    }
                }
            }

            Section {
                snoozeMenu(v)
                Button {
                    Task { await mutate { api, t in try await api.post("/tasks/\(t.id)/pin", PinBody(pinned: !v.status.pinned)) } }
                } label: {
                    ActionRowLabel(
                        title: v.status.pinned ? "Unpin" : "Pin to the top",
                        subtitle: v.status.pinned ? "Return to normal order" : "Keep at the top of your Now",
                        systemImage: v.status.pinned ? "pin.slash" : "pin",
                        tint: .orange
                    )
                }
            } header: {
                Text("For you")
            } footer: {
                Text("Personal to you — doesn't change the task for others.")
            }

            Section("Close without doing") {
                Button { model.confirmClose = "shelved" } label: {
                    ActionRowLabel(
                        title: "Shelve",
                        subtitle: "Pause for now — stays searchable",
                        systemImage: "archivebox",
                        tint: Color(uiColor: .secondaryLabel)
                    )
                }
                Button { model.confirmClose = "expired" } label: {
                    ActionRowLabel(
                        title: "No longer relevant",
                        subtitle: "Close without finishing",
                        systemImage: "xmark.circle",
                        tint: .red,
                        titleColor: .red
                    )
                }
            }
        }
    }

    private func snoozeMenu(_ v: TaskView) -> some View {
        Menu {
            ForEach([("Tomorrow", "tomorrow"), ("This weekend", "next sat"), ("Next week", "next mon"), ("In a month", Fmt.day(.now.addingTimeInterval(30 * 86400)))], id: \.1) { label, when in
                Button(label) { Task { await snooze(when) } }
            }
            if v.status.snoozedUntil != nil {
                Button("Unsnooze") { Task { await snooze(nil) } }
            }
        } label: {
            ActionRowLabel(
                title: "Snooze",
                subtitle: v.status.snoozedUntil.map { "Snoozed until \(Fmt.when($0))" } ?? "Hide from your Now for a while",
                systemImage: "moon.zzz",
                tint: .indigo,
                showMenuIndicator: true
            )
        }
    }

    @ViewBuilder
    private func sheetView(_ which: Sheet, _ t: TaskItem) -> some View {
        switch which {
        case .note: NoteSheet(task: t) { await load() }
        case .handOff: HandOffSheet(task: t) { await load() }
        case .askQuestion: AskQuestionSheet(task: t) { await load() }
        case .answerOther: AnswerQuestionSheet(task: t) { await load() }
        case .waiting: WaitingSheet(task: t) { await load() }
        case .complete: CompleteEarlierSheet(task: t) { await load() }
        case .edit: EditTaskSheet(task: t) { await load() }
        case .attach: AttachSheet(task: t) { await load() }
        case .addPart: AddPartSheet(task: t) { await load() }
        }
    }

    private func waitingText(_ w: Waiting) -> String {
        var s: String
        switch w.kind {
        case "until": s = "until \(w.followUp.map(Fmt.moment) ?? "later")"
        case "task": s = "on another task"
        default: s = w.for.isEmpty ? "on a reply" : "for \(w.for)"
        }
        s += " · since \(Fmt.ago(w.since))"
        if w.kind == "reply", let f = w.followUp { s += " · chase \(Fmt.moment(f))" }
        return s
    }

    private func snooze(_ until: String?) async {
        await mutate { api, t in try await api.post("/tasks/\(t.id)/snooze", SnoozeBody(until: until)) }
    }

    private func load() async {
        await model.load(taskId: taskId, session: session)
    }

    private func mutate(_ fn: (API, TaskItem) async throws -> TaskView) async {
        await model.mutate(taskId: taskId, session: session, fn)
    }

    private func showCopiedFeedback() {
        copiedText = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedText = false
        }
    }
}

private struct PartRow: View {
    @Environment(Session.self) private var session
    let part: TaskItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(iconTint)
                .imageScale(.medium)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if part.isPrivate {
                        Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(part.title)
                        .strikethrough(part.state == "done")
                        .foregroundStyle(part.isClosed ? .secondary : .primary)
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        if part.isClosed {
            switch part.state {
            case "done": return "checkmark.circle.fill"
            case "expired": return "xmark.circle"
            case "shelved": return "archivebox"
            default: return "checkmark.circle"
            }
        }
        if part.question != nil { return "questionmark.circle" }
        if part.state == "waiting" { return "hourglass" }
        return "circle"
    }

    private var iconTint: Color {
        if part.isClosed { return part.state == "done" ? .green : .secondary }
        if part.question != nil { return .accentColor }
        return .secondary
    }

    private var subtitle: String {
        if part.isClosed {
            let when = part.closedAt.map { "\(part.state.capitalized) \(Fmt.ago($0))" } ?? part.state.capitalized
            return [when, part.closeReason].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let who = session.actorName(part.nextActor)
        var pieces: [String] = []
        if part.state == "waiting" {
            if let w = part.waiting, !w.for.isEmpty {
                pieces.append("Waiting for \(w.for)")
            } else {
                pieces.append("Waiting")
            }
        }
        let next = part.nextAction.isEmpty ? "Next: \(who)" : "Next: \(who) — \(part.nextAction)"
        pieces.append(next)
        return pieces.joined(separator: " · ")
    }
}

struct ActivityRow: View {
    @Environment(Session.self) private var session
    let entry: ActivityEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if entry.author.agent != nil {
                    Image(systemName: "sparkles").foregroundStyle(.purple)
                }
                Text(author).font(.caption.weight(.semibold))
                Text(kindLabel).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(Fmt.ago(entry.happenedAt)).font(.caption).foregroundStyle(.secondary)
            }
            if !entry.body.isEmpty {
                MarkdownView(entry.body, style: .callout)
            }
        }
        .padding(.vertical, 2)
    }

    private var author: String {
        let who = entry.author.user.map(session.name(of:)) ?? "Tuit"
        if let agent = entry.author.agent { return "agent:\(agent)\(entry.author.user != nil ? " for \(who)" : "")" }
        return who
    }

    private var kindLabel: String {
        switch entry.kind {
        case "note": ""
        case "state_change": "changed state"
        case "handoff": "handed off"
        case "edit": "edited"
        default: entry.kind.replacingOccurrences(of: "_", with: " ")
        }
    }
}

private struct ActionRowLabel: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    var titleColor: Color = Color(uiColor: .label)
    var showMenuIndicator: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(titleColor)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            Spacer(minLength: 0)
            if showMenuIndicator {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
