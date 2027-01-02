import SwiftUI
import UIKit

/// Share the browser URL so the link works even without the iOS app installed, or export a
/// complete task as plain text for copy-pasting into an agent or external tool.
/// Access still follows the task's existing visibility rules.
enum TaskSharing {
    static func url(server: String, taskID: String) -> URL? {
        guard var parts = URLComponents(string: server),
              parts.scheme == "https" || parts.scheme == "http",
              let host = parts.host, !host.isEmpty else { return nil }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.url?.appending(component: "tasks").appending(component: taskID)
    }

    /// Formats a full task (metadata, question, brief, parts, attachments, and history) as
    /// self-contained plain text. Mirrors `formatTaskPlainText` in `src/domain/export.ts`, using
    /// real household display names rather than "you" and explicit timestamps in the household zone.
    static func plainText(
        _ view: TaskView,
        server: String,
        userName: (String) -> String,
        zone: TimeZone
    ) -> String {
        let t = view.task
        let s = view.status
        let closed = t.isClosed

        func fmtInstant(_ iso: String) -> String {
            guard let date = Fmt.date(iso) else { return iso }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = "yyyy-MM-dd HH:mm xxx"
            return f.string(from: date)
        }

        func fmtMoment(_ m: Moment) -> String {
            switch m {
            case .date(let d): return "\(d) (all day)"
            case .at(let a): return fmtInstant(a)
            }
        }

        func displayUser(_ id: String?) -> String {
            guard let id, !id.isEmpty else { return "system" }
            return userName(id)
        }

        func displayActor(_ a: Actor) -> String {
            switch a {
            case .anyone: return "anyone"
            case .agent(let name): return "agent:\(name)"
            case .user(let id): return displayUser(id)
            }
        }

        func displayAuthor(_ a: Author) -> String {
            if let agent = a.agent {
                return a.user != nil ? "agent:\(agent) (for \(displayUser(a.user)))" : "agent:\(agent)"
            }
            return displayUser(a.user)
        }

        func activityContext(_ e: ActivityEntry) -> [String] {
            guard let data = e.data else { return [] }
            var bits: [String] = []
            if data.questionAnswer != nil { bits.append("answered") }
            if data.questionAsked != nil, let handed = data.handedTo {
                bits.append("asked \(displayActor(handed))")
            } else if let handed = data.handedTo {
                bits.append("handed to \(displayActor(handed))")
            }
            if data.state?.to == "waiting" {
                if let who = data.waiting?.for, !who.isEmpty {
                    bits.append("waiting for \(who)")
                } else {
                    bits.append("waiting")
                }
            } else if data.state?.to == "open", e.kind != "state_change" {
                bits.append("back in play")
            }
            return bits
        }

        var sections: [String] = ["# \(t.title)"]

        var meta: [String] = ["ID: \(t.id) (rev \(t.revision))"]
        if !PendingChange.isLocal(t.id), let url = url(server: server, taskID: t.id) {
            meta.append("URL: \(url.absoluteString)")
        }

        if closed {
            var details: [String] = []
            if let closedAt = t.closedAt { details.append("closed \(fmtInstant(closedAt))") }
            if !t.closeReason.isEmpty { details.append(t.closeReason) }
            meta.append("State: \(t.state)\(details.isEmpty ? "" : " (\(details.joined(separator: " — ")))")")
        } else {
            meta.append("State: \(t.state)")
        }

        if let area = t.area, !area.isEmpty { meta.append("Area: #\(area)") }
        if t.isPrivate { meta.append("Visibility: private") }
        let priority = s.priority ?? (s.pinned ? "P0" : "P1")
        if priority != "P1" { meta.append("Priority: \(priority)") }

        if !closed {
            var statusBits: [String] = []
            if let urgent = s.urgent, !urgent.isEmpty {
                statusBits.append(urgent)
            } else if !s.label.isEmpty {
                statusBits.append(s.label)
            }
            if let held = s.held, !held.isEmpty, held != t.state {
                statusBits.append(held)
            }
            if !statusBits.isEmpty { meta.append("Status: \(statusBits.joined(separator: " · "))") }
        }
        if let snoozed = s.snoozedUntil { meta.append("Snoozed until: \(fmtInstant(snoozed))") }

        if !closed {
            let nextAction = t.nextAction.isEmpty ? "" : " — \(t.nextAction)"
            meta.append("Next: \(displayActor(t.nextActor))\(nextAction)")
        }
        meta.append("Owner: \(displayUser(t.owner))")
        if !t.doneMeans.isEmpty { meta.append("Done means: \(t.doneMeans)") }

        if let w = t.waiting {
            let what: String
            switch w.kind {
            case "task":
                if let taskId = w.taskId, !taskId.isEmpty {
                    what = "on task \(taskId)"
                } else {
                    what = "on another task"
                }
            case "until":
                what = w.followUp.map { "until \(fmtMoment($0))" } ?? "until later"
            default:
                what = w.for.isEmpty ? "for reply" : "for \(w.for)"
            }
            var detail = ["since \(fmtInstant(w.since))"]
            if w.kind != "until", let followUp = w.followUp {
                detail.append("follow up \(fmtMoment(followUp))")
            }
            meta.append("Waiting: \(what) (\(detail.joined(separator: "; ")))")
        }

        if let parent = view.partOf {
            meta.append("Part of: \(parent.title) (\(parent.id))")
        } else if let parentId = t.parentId, let parentTitle = t.parentTitle {
            meta.append("Part of: \(parentTitle) (\(parentId))")
        }

        if let mergedInto = view.mergedIntoTask {
            meta.append("Merged into: \(mergedInto.title) (\(mergedInto.id))")
        }
        if let mergedFrom = view.mergedFrom, !mergedFrom.isEmpty {
            meta.append("Merged from: \(mergedFrom.map { "\($0.title) (\($0.id))" }.joined(separator: ", "))")
        }
        if let waitingOnThis = view.waitingOnThis, !waitingOnThis.isEmpty {
            meta.append("Waiting on this: \(waitingOnThis.map { "\($0.title) (\($0.id))" }.joined(separator: ", "))")
        }

        if let r = t.recurrence {
            let cadence = r.mode == "since_done"
                ? "every \(r.everyDays) days since done"
                : "every \(r.everyDays) days after completion"
            var extra: [String] = []
            if let lastDone = t.lastDoneAt { extra.append("last done \(fmtInstant(lastDone))") }
            if let routineLabel = s.routine?.label, !routineLabel.isEmpty { extra.append(routineLabel) }
            meta.append("Routine: \(cadence)\(extra.isEmpty ? "" : " (\(extra.joined(separator: " · ")))")")
        }

        if !t.requires.isEmpty { meta.append("Requires: \(t.requires.joined(separator: ", "))") }
        if !t.prefers.isEmpty { meta.append("Prefers: \(t.prefers.joined(separator: ", "))") }

        if let available = t.availableFrom { meta.append("Available from: \(fmtMoment(available))") }
        if let target = t.target { meta.append("Target: \(fmtMoment(target))") }
        if let deadline = t.deadline { meta.append("Deadline: \(fmtMoment(deadline))") }
        if let expires = t.expires { meta.append("Expires: \(fmtMoment(expires))") }

        if let claim = t.claim {
            let side = claim.sideEffects ? " (side effects)" : ""
            meta.append("Claim: agent:\(claim.agent) until \(fmtInstant(claim.expiresAt))\(side)")
        }

        if let externalKeys = t.externalKeys, !externalKeys.isEmpty {
            meta.append("External keys:")
            for (k, v) in externalKeys.sorted(by: { $0.key < $1.key }) {
                meta.append(v.isEmpty ? "- \(k)" : "- \(k): \(v)")
            }
        }

        meta.append("Created: \(fmtInstant(t.createdAt)) by \(displayAuthor(t.createdBy))")
        if t.updatedAt != t.createdAt {
            meta.append("Updated: \(fmtInstant(t.updatedAt))")
        }
        sections.append(meta.joined(separator: "\n"))

        if let q = t.question {
            var qLines = [
                "## Question",
                "",
                q.prompt,
                "Returns to: \(displayActor(q.returnTo))",
                "",
                "Options:",
            ]
            for opt in q.options {
                let rec = opt.recommended == true ? " (recommended)" : ""
                let desc = opt.description.flatMap { $0.isEmpty ? nil : " — \($0)" } ?? ""
                qLines.append("- \(opt.label)\(rec)\(desc)")
            }
            sections.append(qLines.joined(separator: "\n"))
        }

        let brief = t.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        if !brief.isEmpty {
            sections.append("## Brief\n\n\(brief)")
        }

        if let parts = view.parts, !parts.isEmpty {
            let partLines = parts.map { p -> String in
                let box = p.state == "done" ? "[x]" : (p.state == "expired" || p.state == "shelved") ? "[-]" : "[ ]"
                let detail: String
                if p.isClosed {
                    detail = "\(p.id), \(p.state)\(p.closeReason.isEmpty ? "" : ": \(p.closeReason)")"
                } else {
                    let action = p.nextAction.isEmpty ? "" : " — \(p.nextAction)"
                    detail = "\(p.id), \(p.state), next: \(displayActor(p.nextActor))\(action)"
                }
                return "- \(box) \(p.title) (\(detail))"
            }
            sections.append("## Parts\n\n\(partLines.joined(separator: "\n"))")
        }

        if !t.attachments.isEmpty {
            let attLines = t.attachments.map { a -> String in
                (!a.title.isEmpty && a.title != a.url) ? "- \(a.title): \(a.url)" : "- \(a.url)"
            }
            sections.append("## Attachments\n\n\(attLines.joined(separator: "\n"))")
        }

        if let activity = view.activity, !activity.isEmpty {
            let entries = activity.map { e -> String in
                let when = fmtInstant(e.happenedAt)
                let late: String
                if let hap = Fmt.date(e.happenedAt), let rec = Fmt.date(e.recordedAt),
                   abs(rec.timeIntervalSince(hap)) > 3600 {
                    late = " (recorded \(fmtInstant(e.recordedAt)))"
                } else {
                    late = ""
                }
                let author = displayAuthor(e.author)
                let ctx = activityContext(e)
                let suffix = ctx.isEmpty ? "" : " (\(ctx.joined(separator: " · ")))"
                let head = "### \(when)\(late) · \(author) · \(e.kind)\(suffix)"
                let body = e.body.trimmingCharacters(in: .whitespacesAndNewlines)
                return body.isEmpty ? head : "\(head)\n\(body)"
            }
            sections.append("## History\n\n\(entries.joined(separator: "\n\n"))")
        }

        return sections.joined(separator: "\n\n")
    }
}

struct TaskShareButton: View {
    @Environment(Session.self) private var session
    let task: TaskItem

    var body: some View {
        // A capture that hasn't synced has no address yet.
        if !PendingChange.isLocal(task.id), let url = TaskSharing.url(server: session.serverURL, taskID: task.id) {
            ShareLink(item: url, preview: SharePreview(task.title)) {
                Label("Share task", systemImage: "square.and.arrow.up")
            }
        }
    }
}

struct TaskCopyPlainTextButton: View {
    @Environment(Session.self) private var session
    let view: TaskView
    var copied: Bool = false
    var onCopied: () -> Void

    var body: some View {
        Button {
            let text = TaskSharing.plainText(
                view,
                server: session.serverURL,
                userName: { session.name(of: $0) },
                zone: Household.zone
            )
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onCopied()
        } label: {
            Label(
                copied ? "Copied" : "Copy as plain text",
                systemImage: copied ? "checkmark" : "doc.on.doc"
            )
        }
        .accessibilityLabel("Copy task as plain text")
        .accessibilityIdentifier("task-copy-text-button")
    }
}
