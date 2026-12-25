import Foundation
import Testing
@testable import Tuit

@Suite @MainActor
struct WidgetTests {
    private func makeTask(
        id: String,
        title: String,
        area: String? = nil,
        brief: String = "",
        state: String = "open",
        openParts: Int? = nil
    ) -> TaskItem {
        TaskItem(
            id: id,
            title: title,
            brief: brief,
            nextAction: "",
            doneMeans: "",
            owner: "alex",
            visibility: "household",
            nextActor: .user("alex"),
            actorSince: "2026-10-01T00:00:00Z",
            state: state,
            closeReason: "",
            closedAt: nil,
            waiting: nil,
            availableFrom: nil,
            target: nil,
            deadline: nil,
            expires: nil,
            area: area,
            requires: [],
            prefers: [],
            recurrence: nil,
            attachments: [],
            openParts: openParts,
            lastDoneAt: nil,
            lastSkipAt: nil,
            claim: nil,
            revision: 3,
            createdAt: "2026-10-01T00:00:00Z",
            updatedAt: "2026-10-01T00:00:00Z",
            createdBy: Author(user: "alex", agent: nil)
        )
    }

    private func makeItem(
        id: String,
        title: String,
        why: String = "",
        urgent: Bool = false,
        pinned: Bool = false,
        area: String? = nil,
        brief: String = "",
        openParts: Int? = nil
    ) -> QueueItem {
        QueueItem(
            task: makeTask(id: id, title: title, area: area, brief: brief, openParts: openParts),
            why: why,
            label: why,
            urgent: urgent,
            stale: false,
            snoozedUntil: nil,
            pinned: pinned
        )
    }

    private func makeNow(
        area: String? = nil,
        areas: [String] = [],
        plan: [NowView.PlanRow] = [],
        newItems: [QueueItem] = [],
        also: [QueueItem] = [],
        moreCount: Int = 0,
        urgent: [QueueItem] = [],
        enoughUntil: String? = nil,
        waitingCount: Int = 0,
        restingCount: Int = 0
    ) -> NowView {
        NowView(
            date: "2026-10-01",
            area: area,
            areas: areas,
            plan: plan,
            newItems: newItems,
            also: also,
            moreCount: moreCount,
            urgent: urgent,
            enoughUntil: enoughUntil,
            waitingCount: waitingCount,
            restingCount: restingCount,
            away: nil
        )
    }

    @Test func snapshotPrioritizesUrgentPlanNewAndDeduplicates() {
        let urgent = makeItem(id: "u1", title: "Renew passport", why: "deadline tomorrow", urgent: true)
        let planOpen = makeItem(id: "p1", title: "Water plants", why: "last done 4d ago")
        let planDone = makeItem(id: "p2", title: "Pay electricity", why: "target today")
        let newOne = makeItem(id: "n1", title: "Reply to builder", why: "handed to you")
        let alsoOne = makeItem(id: "a1", title: "Organize garage", why: "")

        let now = makeNow(
            areas: ["home", "tuit"],
            plan: [
                NowView.PlanRow(item: urgent, done: false),
                NowView.PlanRow(item: planOpen, done: false),
                NowView.PlanRow(item: planDone, done: true),
            ],
            newItems: [newOne],
            also: [alsoOne],
            moreCount: 2,
            urgent: [urgent],
            waitingCount: 1
        )
        let snap = WidgetNowSnapshot.from(now: now, serverURL: "https://tuit.example.com", timezone: "Australia/Sydney")

        #expect(snap.urgentCount == 1)
        #expect(snap.totalPlanCount == 3)
        #expect(snap.donePlanCount == 1)
        #expect(snap.remainingCount == 3) // u1, p1, n1 (deduplicated)
        #expect(snap.actionableRows.map(\.id) == ["u1", "p1", "n1"])
        #expect(snap.displayRows(limit: 5, includeDonePlan: true, includeAlso: true).map(\.id) == ["u1", "p1", "n1", "p2", "a1"])
        #expect(snap.inlineSummary == "Urgent: Renew passport")
        #expect(snap.cornerLabel == "1 urgent")
    }

    @Test func actionableRowsIncludesAlsoOnlyWhenPlanAndNewItemsAreEmpty() {
        let planDone = makeItem(id: "pDone", title: "Finished plan item")
        let newOne = makeItem(id: "n1", title: "New handoff")
        let alsoOne = makeItem(id: "a1", title: "Fallback item")

        let allDonePlan = WidgetNowSnapshot.from(
            now: makeNow(plan: [NowView.PlanRow(item: planDone, done: true)], also: [alsoOne]),
            serverURL: nil,
            timezone: nil
        )
        #expect(allDonePlan.actionableRows.isEmpty)

        let onlyNew = WidgetNowSnapshot.from(
            now: makeNow(newItems: [newOne], also: [alsoOne]),
            serverURL: nil,
            timezone: nil
        )
        #expect(onlyNew.actionableRows.map(\.id) == ["n1"])

        let emptyPlanAndNew = WidgetNowSnapshot.from(
            now: makeNow(also: [alsoOne]),
            serverURL: nil,
            timezone: nil
        )
        #expect(emptyPlanAndNew.actionableRows.map(\.id) == ["a1"])
    }

    @Test func restingSnapshotHidesNonUrgentItemsAndSchedulesEarlyRefresh() throws {
        let urgent = makeItem(id: "u1", title: "Urgent task", why: "deadline today", urgent: true)
        let planOpen = makeItem(id: "p1", title: "Regular task")
        let base = try #require(Fmt.date("2026-10-01T10:00:00Z"))
        let untilSoon = "2026-10-01T10:05:00Z"

        let restingWithoutUrgent = WidgetNowSnapshot.from(
            now: makeNow(
                plan: [NowView.PlanRow(item: planOpen, done: false)],
                enoughUntil: untilSoon,
                restingCount: 1
            ),
            serverURL: nil,
            timezone: nil
        )
        #expect(restingWithoutUrgent.isResting)
        #expect(restingWithoutUrgent.actionableRows.isEmpty)
        #expect(restingWithoutUrgent.remainingCount == 0)
        #expect(restingWithoutUrgent.inlineSummary == "Enough for now")
        #expect(restingWithoutUrgent.cornerLabel == "Resting")
        let next = restingWithoutUrgent.nextRefreshDate(from: base)
        let expected = try #require(Fmt.date(untilSoon)).addingTimeInterval(5)
        #expect(abs(next.timeIntervalSince(expected)) < 1)

        var restingWithUrgent = restingWithoutUrgent
        restingWithUrgent.now?.urgent = [urgent]
        #expect(restingWithUrgent.actionableRows.map(\.id) == ["u1"])
        #expect(restingWithUrgent.remainingCount == 1)
    }

    @Test func quickCompleteRespectsOpenPartsAndDoneState() {
        let normal = WidgetNowRow(item: makeItem(id: "a", title: "Normal"), section: .plan, done: false)
        let done = WidgetNowRow(item: makeItem(id: "b", title: "Done"), section: .plan, done: true)
        let parentWithParts = WidgetNowRow(item: makeItem(id: "c", title: "Parent", openParts: 2), section: .plan, done: false)

        #expect(normal.canQuickComplete)
        #expect(!done.canQuickComplete)
        #expect(!parentWithParts.canQuickComplete)
    }

    @Test func snapshotStorePersistsDefaultAndAreaSnapshotsAndClearsAll() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "tuit-widget-tests-\(UUID())")
        let store = WidgetSnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }

        let allNow = makeNow(area: nil, areas: ["home", "tuit"])
        let homeNow = makeNow(area: "home", areas: ["home", "tuit"])
        store.save(.from(now: allNow, serverURL: "https://tuit.example.com", timezone: "Australia/Sydney"))
        store.save(.from(now: homeNow, serverURL: "https://tuit.example.com", timezone: "Australia/Sydney"))

        #expect(store.knownAreas() == ["home", "tuit"])
        #expect(store.load(area: nil)?.area == nil)
        #expect(store.load(area: "home")?.area == "home")

        store.clearAll()
        #expect(store.load(area: nil) == nil)
        #expect(store.load(area: "home") == nil)
    }

    @Test func watchWireTrimsLargePayloadsAndRoundTrips() throws {
        let longBrief = String(repeating: "a", count: 800)
        let alsoItems = (1...20).map { i in
            makeItem(id: "a\(i)", title: "Task \(i)", brief: longBrief)
        }
        let now = makeNow(
            areas: ["home"],
            plan: [NowView.PlanRow(item: makeItem(id: "p1", title: "Plan 1", brief: longBrief), done: false)],
            also: alsoItems,
            moreCount: 5,
            waitingCount: 2
        )
        let original = WidgetNowSnapshot.from(now: now, serverURL: "https://tuit.example.com", timezone: "Australia/Sydney")
        let encoded = try #require(WatchWire.encode(original))
        let decoded = try #require(WatchWire.decode(encoded))

        #expect(decoded.now?.also.count == 12)
        #expect(decoded.now?.moreCount == 13) // 5 + (20 - 12)
        #expect((decoded.now?.plan.first?.item.task.brief.count ?? 0) <= 301)
    }

    @Test func appNavigationOpenNowAndCaptureDeepLinks() {
        let nav = AppNavigation()
        nav.tab = "tasks"
        nav.nowPath = ["old-task"]
        let beforeFocus = nav.captureFocusTick

        nav.openNow(area: "#Home")
        #expect(nav.tab == "now")
        #expect(nav.nowArea == "home")
        #expect(nav.nowPath.isEmpty)
        #expect(nav.captureFocusTick == beforeFocus)

        nav.openCapture(area: nil)
        #expect(nav.tab == "now")
        #expect(nav.nowArea == nil)
        #expect(nav.captureFocusTick == beforeFocus + 1)
    }

    @Test func deepLinkURLsIncludeOptionalArea() {
        let all = WidgetNowSnapshot.placeholder
        #expect(all.deepLinkURL.absoluteString == "tuit://now")
        #expect(all.captureURL.absoluteString == "tuit://capture")
        #expect(WidgetNowSnapshot.taskURL(id: "abc123").absoluteString == "tuit://tasks/abc123")

        var narrowed = all
        narrowed.area = "home"
        #expect(narrowed.deepLinkURL.absoluteString == "tuit://now?area=home")
        #expect(narrowed.captureURL.absoluteString == "tuit://capture?area=home")
    }

    private nonisolated static func onMainThread() -> Bool {
        Thread.isMainThread
    }

    @Test func backgroundRefreshRunsFromBackgroundQueueWithoutMainActorTrap() async {
        nonisolated final class State: @unchecked Sendable {
            var scheduledOffMain = false
            var expirationInstalledSynchronously = false
            var ranWorkOnMain = false
        }
        let state = State()
        let bgQueue = DispatchQueue(label: "dev.andrewgarrett.tuit.test.bg-refresh")

        let success = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            bgQueue.async {
                WatchSync.runBackgroundRefresh(
                    installExpirationHandler: { _ in
                        state.expirationInstalledSynchronously = !Self.onMainThread()
                    },
                    complete: { ok in
                        continuation.resume(returning: ok)
                    },
                    scheduleNext: {
                        state.scheduledOffMain = !Self.onMainThread()
                    },
                    work: {
                        MainActor.assertIsolated()
                        state.ranWorkOnMain = Self.onMainThread()
                    }
                )
            }
        }

        #expect(success)
        #expect(state.scheduledOffMain)
        #expect(state.expirationInstalledSynchronously)
        #expect(state.ranWorkOnMain)
    }

    @Test func backgroundRefreshExpirationFromBackgroundQueueCancelsWork() async {
        nonisolated final class Box: @unchecked Sendable {
            var expire: (@Sendable () -> Void)?
        }
        let box = Box()
        let bgQueue = DispatchQueue(label: "dev.andrewgarrett.tuit.test.bg-expire")

        let success = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            bgQueue.async {
                WatchSync.runBackgroundRefresh(
                    installExpirationHandler: { handler in
                        box.expire = handler
                    },
                    complete: { ok in
                        continuation.resume(returning: ok)
                    },
                    scheduleNext: {},
                    work: {
                        bgQueue.async { box.expire?() }
                        try? await Task.sleep(for: .seconds(10))
                    }
                )
            }
        }

        #expect(!success)
    }

    @Test func displayPageSlicesDeduplicatesAndClampsOutOfRangePages() {
        let u1 = makeItem(id: "u1", title: "Urgent 1", urgent: true)
        let p1 = makeItem(id: "p1", title: "Plan 1")
        let p2 = makeItem(id: "p2", title: "Plan 2")
        let pDone = makeItem(id: "pDone", title: "Plan Done")
        let n1 = makeItem(id: "n1", title: "New 1")
        let a1 = makeItem(id: "a1", title: "Also 1")
        let a2 = makeItem(id: "a2", title: "Also 2")
        let a3 = makeItem(id: "a3", title: "Also 3")

        let now = makeNow(
            areas: ["home"],
            plan: [
                NowView.PlanRow(item: u1, done: false), // duplicates urgent
                NowView.PlanRow(item: p1, done: false),
                NowView.PlanRow(item: p2, done: false),
                NowView.PlanRow(item: pDone, done: true),
            ],
            newItems: [n1],
            also: [a1, a2, a3],
            urgent: [u1]
        )
        let snap = WidgetNowSnapshot.from(now: now, serverURL: nil, timezone: nil)

        // 7 open deduplicated items: u1, p1, p2, n1, a1, a2, a3
        let page0 = snap.displayPage(index: 0, pageSize: 3, includeDonePlan: false, includeAlso: true)
        #expect(page0.rows.map(\.id) == ["u1", "p1", "p2"])
        #expect(page0.pageIndex == 0)
        #expect(page0.pageCount == 3)
        #expect(page0.totalRows == 7)
        #expect(page0.startIndex == 0)
        #expect(page0.endIndex == 3)
        #expect(page0.isPaginated)
        #expect(!page0.canGoPrevious)
        #expect(page0.canGoNext)

        let page1 = snap.displayPage(index: 1, pageSize: 3, includeDonePlan: false, includeAlso: true)
        #expect(page1.rows.map(\.id) == ["n1", "a1", "a2"])
        #expect(page1.pageIndex == 1)
        #expect(page1.startIndex == 3)
        #expect(page1.endIndex == 6)
        #expect(page1.canGoPrevious)
        #expect(page1.canGoNext)

        let page2 = snap.displayPage(index: 2, pageSize: 3, includeDonePlan: false, includeAlso: true)
        #expect(page2.rows.map(\.id) == ["a3"])
        #expect(page2.pageIndex == 2)
        #expect(page2.startIndex == 6)
        #expect(page2.endIndex == 7)
        #expect(page2.canGoPrevious)
        #expect(!page2.canGoNext)

        // Out-of-range indices clamp to valid bounds.
        let clampedHigh = snap.displayPage(index: 99, pageSize: 3, includeDonePlan: false, includeAlso: true)
        #expect(clampedHigh == page2)
        let clampedLow = snap.displayPage(index: -4, pageSize: 3, includeDonePlan: false, includeAlso: true)
        #expect(clampedLow == page0)

        // Including done plan items yields 8 rows -> 2 pages of 6 for Large widget.
        let large0 = snap.displayPage(index: 0, pageSize: WidgetPageFamily.large.pageSize, includeDonePlan: true, includeAlso: true)
        let large1 = snap.displayPage(index: 1, pageSize: WidgetPageFamily.large.pageSize, includeDonePlan: true, includeAlso: true)
        #expect(large0.totalRows == 8)
        #expect(large0.pageCount == 2)
        #expect(large0.rows.map(\.id) == ["u1", "p1", "p2", "n1", "pDone", "a1"])
        #expect(large1.rows.map(\.id) == ["a2", "a3"])

        // Resting snapshot pages only through urgent items.
        var restingNow = now
        restingNow.enoughUntil = "2026-10-02T04:00:00Z"
        restingNow.urgent = [
            makeItem(id: "u1", title: "U1", urgent: true),
            makeItem(id: "u2", title: "U2", urgent: true),
            makeItem(id: "u3", title: "U3", urgent: true),
            makeItem(id: "u4", title: "U4", urgent: true),
        ]
        let restingSnap = WidgetNowSnapshot.from(now: restingNow, serverURL: nil, timezone: nil)
        let restingPage1 = restingSnap.displayPage(index: 1, pageSize: 3, includeDonePlan: true, includeAlso: true)
        #expect(restingPage1.totalRows == 4)
        #expect(restingPage1.pageCount == 2)
        #expect(restingPage1.rows.map(\.id) == ["u4"])

        // Empty snapshot yields empty non-paginated page.
        let empty = WidgetNowSnapshot.signedOut().displayPage(index: 2, pageSize: 3)
        #expect(empty.rows.isEmpty)
        #expect(empty.pageCount == 0)
        #expect(!empty.isPaginated)
        #expect(!empty.canGoPrevious)
        #expect(!empty.canGoNext)
    }

    @Test func pageStoreIsolatesFamiliesAreasAndCacheWindow() {
        let suite = "dev.andrewgarrett.tuit.tests.pages.\(UUID().uuidString)"
        let store = WidgetPageStore(suiteName: suite)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let defaults = UserDefaults(suiteName: suite)
        defaults?.set("https://tuit.example.com", forKey: TuitGroup.serverURLKey)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshotSavedAt = base.addingTimeInterval(-60)

        #expect(store.page(area: nil, family: .medium) == 0)
        #expect(!store.shouldUseCachedSnapshot(area: nil, family: .medium, snapshotSavedAt: snapshotSavedAt, now: base))

        store.setPage(2, area: nil, family: .medium, now: base)
        store.setPage(1, area: nil, family: .large, now: base)
        store.setPage(3, area: "home", family: .medium, now: base)
        store.setPage(4, area: "all", family: .medium, now: base) // must not collide with nil ("All areas")
        store.setPage(-5, area: "work", family: .small, now: base)

        #expect(store.page(area: nil, family: .medium) == 2)
        #expect(store.page(area: nil, family: .large) == 1)
        #expect(store.page(area: "home", family: .medium) == 3)
        #expect(store.page(area: "#Home", family: .medium) == 3)
        #expect(store.page(area: "all", family: .medium) == 4)
        #expect(store.page(area: "work", family: .small) == 0)

        // Immediately after a page turn, timeline reloads may serve the cached snapshot.
        #expect(store.shouldUseCachedSnapshot(area: nil, family: .medium, snapshotSavedAt: snapshotSavedAt, now: base.addingTimeInterval(2)))
        // Once the cache window expires, timeline reloads fetch fresh data.
        #expect(!store.shouldUseCachedSnapshot(area: nil, family: .medium, snapshotSavedAt: snapshotSavedAt, now: base.addingTimeInterval(30)))
        // A newer snapshot saved after the page turn also bypasses the cache shortcut.
        #expect(!store.shouldUseCachedSnapshot(area: nil, family: .medium, snapshotSavedAt: base.addingTimeInterval(1), now: base.addingTimeInterval(2)))

        // Clearing pending turns for an area only clears turns, preserving the page index.
        store.clearPendingPageTurn(area: nil)
        #expect(!store.shouldUseCachedSnapshot(area: nil, family: .medium, snapshotSavedAt: snapshotSavedAt, now: base.addingTimeInterval(2)))
        #expect(store.page(area: nil, family: .medium) == 2)
        #expect(store.shouldUseCachedSnapshot(area: "home", family: .medium, snapshotSavedAt: snapshotSavedAt, now: base.addingTimeInterval(2)))

        // clearAll removes page keys without touching unrelated App Group settings.
        store.clearAll()
        #expect(store.page(area: nil, family: .medium) == 0)
        #expect(store.page(area: "home", family: .medium) == 0)
        #expect(defaults?.string(forKey: TuitGroup.serverURLKey) == "https://tuit.example.com")
    }
}
