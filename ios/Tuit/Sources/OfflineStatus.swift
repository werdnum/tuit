import SwiftUI

struct OfflineBanner: View {
    @Environment(Session.self) private var session
    var body: some View {
        if let store = session.offlineStore, store.offline || !store.pending.isEmpty || store.storageError != nil {
            VStack(alignment: .leading, spacing: 3) {
                Label(title(store), systemImage: icon(store))
                    .font(.callout.weight(.medium))
                if let date = store.lastSaved, store.offline {
                    Text("Saved data from \(date.formatted(date: .abbreviated, time: .shortened)). Dates and urgency may have changed.").font(.caption)
                }
                let waiting = store.pending.count - store.conflicts.count
                if waiting > 0 {
                    Text("\(waiting) \(waiting == 1 ? "change" : "changes") saved on this phone. \(waiting == 1 ? "It syncs" : "They sync") when Tuit is reachable.").font(.caption)
                }
                if !store.conflicts.isEmpty {
                    Text("\(store.conflicts.count) \(store.conflicts.count == 1 ? "change needs" : "changes need") your choice. Open the task, or see Settings.").font(.caption)
                }
                if let error = store.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.regularMaterial)
        }
    }

    private func title(_ store: OfflineStore) -> String {
        if store.offline { return "Offline · showing saved data" }
        return store.pending.count > store.conflicts.count ? "Changes waiting to sync" : "Changes need your choice"
    }

    private func icon(_ store: OfflineStore) -> String {
        if store.offline { return "wifi.slash" }
        return store.pending.count > store.conflicts.count ? "arrow.triangle.2.circlepath" : "exclamationmark.arrow.triangle.2.circlepath"
    }
}

/// A saved change the server wouldn't take, and what to do about it. When someone else changed
/// the same thing, shows both versions side by side.
struct RefusedChangeView: View {
    @Environment(Session.self) private var session
    let change: PendingChange
    var done: () async -> Void = {}
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(change.label).font(.callout.weight(.semibold))
            Text(change.problem ?? "").font(.callout).foregroundStyle(.red)
            if let conflict = change.conflict {
                ForEach(conflict.fields, id: \.self) { field in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(PendingChange.fieldName(field).capitalizedFirst).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        LabeledContent("Yours", value: text(field, mine(conflict.current)))
                        LabeledContent("Theirs", value: text(field, conflict.current))
                    }
                    .font(.callout)
                }
                HStack {
                    Button(change.operation == .answer ? "Add mine as a note" : "Use mine") { settle { try $0.retry(change.id) } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("conflict-use-mine")
                    Button("Keep theirs") { settle { try $0.keepTheirs(change.id) } }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("conflict-keep-theirs")
                }
                Text("Anything else in this change, such as a note, is kept either way.").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Try again") { settle { try $0.retry(change.id) } }
                    .buttonStyle(.bordered)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .padding(.vertical, 4)
    }

    private func settle(_ choose: (OfflineStore) throws -> Void) {
        guard let store = session.offlineStore else { return }
        do { try choose(store) } catch { self.error = error.localizedDescription }
        Task {
            await session.syncNow()
            await done()
        }
    }

    private func mine(_ current: TaskItem) -> TaskItem {
        var task = current
        change.apply(to: &task, me: session.me?.user?.id ?? "")
        return task
    }

    private func text(_ field: String, _ t: TaskItem) -> String {
        let value = switch field {
        case "title": t.title
        case "brief": t.brief
        case "next_action": t.nextAction
        case "done_means": t.doneMeans
        case "visibility": t.visibility
        case "area": t.area ?? ""
        case "target": date(field, t.target)
        case "deadline": date(field, t.deadline)
        case "available_from": date(field, t.availableFrom)
        case "expires": date(field, t.expires)
        case "next_actor": session.actorName(t.nextActor)
        case "question": t.question?.prompt ?? "answered"
        case "state": t.waiting.map { $0.for.isEmpty ? "waiting" : "waiting for \($0.for)" } ?? t.state
        default: ""
        }
        return value.isEmpty ? "none" : value
    }

    private func date(_ field: String, _ moment: Moment?) -> String { moment.map(Fmt.moment) ?? "" }
}

struct OfflineChangesSection: View {
    @Environment(Session.self) private var session
    @State private var error: String?
    @State private var discard: String?

    var body: some View {
        if let store = session.offlineStore {
            Section("Saved changes") {
                if store.pending.isEmpty { Text("Everything is synced.").foregroundStyle(.secondary) }
                ForEach(store.pending) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        if item.problem == nil { Text(item.label) }
                        Text(item.savedAt.formatted()).font(.caption).foregroundStyle(.secondary)
                        if item.problem != nil {
                            RefusedChangeView(change: item)
                        } else {
                            Text("Waiting to sync").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Discard saved change", role: .destructive) { discard = item.id }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Sync now") { Task { await session.syncNow() } }.disabled(store.syncing)
                Text("Enough for now, showing more of a list and area settings need a connection.").font(.caption).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .confirmationDialog("Discard this saved change?", isPresented: Binding(get: { discard != nil }, set: { if !$0 { discard = nil } })) {
                Button("Discard", role: .destructive) {
                    if let discard {
                        do {
                            try store.remove(discard)
                            session.bumpChangeTick()
                        } catch { self.error = error.localizedDescription }
                    }
                    discard = nil
                }
            } message: { Text("A change whose response was lost may already be on the server. Check the task first. Discarding a capture also discards changes made to it since.") }
        }
    }
}
