import Foundation
import Observation
import WatchConnectivity
import WidgetKit

/// Bridges WatchConnectivity updates from the iPhone into the watch's App Group snapshot
/// and reloads watchOS complications.
@Observable
final class WatchSessionManager: NSObject {
    static let shared = WatchSessionManager()

    private(set) var snapshot: WidgetNowSnapshot
    private(set) var isRefreshing = false
    private(set) var isReachable = false
    var error: String?

    private var activated = false

    private override init() {
        snapshot = WidgetSnapshotStore.shared.load(area: nil) ?? .signedOut()
        super.init()
    }

    func activate() {
        guard !activated, WCSession.isSupported() else { return }
        activated = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
        if let incoming = WatchWire.decode(session.receivedApplicationContext) {
            apply(incoming)
        }
    }

    func apply(_ incoming: WidgetNowSnapshot) {
        snapshot = incoming
        if incoming.signedIn {
            WidgetSnapshotStore.shared.save(incoming)
        } else {
            WidgetSnapshotStore.shared.clearAll()
            WidgetSnapshotStore.shared.save(incoming)
        }
        if let tz = incoming.timezone.flatMap(TimeZone.init(identifier:)) {
            Household.zone = tz
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    private nonisolated enum PhoneReply: Sendable {
        case snapshot(WidgetNowSnapshot)
        case error(String)
        case empty
    }

    /// Sends a WatchConnectivity message from a `nonisolated` context so `replyHandler` and
    /// `errorHandler` (which WatchConnectivity invokes on a background queue) never inherit
    /// `@MainActor` isolation and trigger a dynamic main-queue assertion.
    private nonisolated static func sendCommand(
        _ command: String,
        taskID: String? = nil,
        expectedRevision: Int? = nil
    ) async -> PhoneReply {
        var message: [String: Any] = [WatchWire.commandKey: command]
        if let taskID { message[WatchWire.taskIDKey] = taskID }
        if let expectedRevision { message[WatchWire.revisionKey] = expectedRevision }

        return await withCheckedContinuation { continuation in
            WCSession.default.sendMessage(message) { @Sendable reply in
                if let incoming = WatchWire.decode(reply) {
                    continuation.resume(returning: .snapshot(incoming))
                } else if let err = reply[WatchWire.errorKey] as? String {
                    continuation.resume(returning: .error(err))
                } else {
                    continuation.resume(returning: .empty)
                }
            } errorHandler: { @Sendable err in
                continuation.resume(returning: .error(err.localizedDescription))
            }
        }
    }

    func refreshFromPhone() async {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        isRefreshing = true
        error = nil
        defer { isRefreshing = false }

        switch await Self.sendCommand(WatchWire.commandRefresh) {
        case .snapshot(let incoming):
            apply(incoming)
        case .error(let message):
            error = message
        case .empty:
            break
        }
    }

    func completeTask(id: String, expectedRevision: Int) async -> Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            error = "iPhone not reachable."
            return false
        }
        isRefreshing = true
        error = nil
        defer { isRefreshing = false }

        switch await Self.sendCommand(WatchWire.commandComplete, taskID: id, expectedRevision: expectedRevision) {
        case .snapshot(let incoming):
            apply(incoming)
            return true
        case .error(let message):
            error = message
            return false
        case .empty:
            error = "Couldn't complete task."
            return false
        }
    }
}

extension WatchSessionManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let reachable = session.isReachable
        let incoming = WatchWire.decode(session.receivedApplicationContext)
        Task { @MainActor in
            self.isReachable = reachable
            if let incoming {
                self.apply(incoming)
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isReachable = reachable
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let incoming = WatchWire.decode(applicationContext) else { return }
        Task { @MainActor in
            self.apply(incoming)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let incoming = WatchWire.decode(userInfo) else { return }
        Task { @MainActor in
            self.apply(incoming)
        }
    }
}
