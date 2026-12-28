import Foundation
import Testing
import HubCore

struct HubStoreTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let build = ActivityKey(source: "cli", id: UUID().uuidString.lowercased())
    private let install = ActivityKey(source: "cli", id: UUID().uuidString.lowercased())
    private let copy = ActivityKey(source: "files", id: UUID().uuidString.lowercased())

    private func job(_ key: ActivityKey, _ seq: Int = 1, _ state: ActivityState = .running,
                     progress: Double? = nil, offset: TimeInterval = 0) -> Activity {
        Activity(source: key.source, id: key.id, seq: seq, title: "task", state: state,
                 progress: progress, startedAt: start.addingTimeInterval(offset),
                 updatedAt: start.addingTimeInterval(TimeInterval(seq)))
    }

    private func running(_ keys: ActivityKey...) throws -> HubStore {
        var store = HubStore()
        for key in keys { try store.apply(job(key), now: 0) }
        return store
    }

    @Test func firstSnapshotMayBeTerminal() throws {
        var store = HubStore()
        let finished = job(build, 7, .succeeded)
        let applied = try store.apply(finished, now: 3)
        #expect(applied)
        let alerts = store.takeAlerts()
        #expect(alerts == [.succeeded(finished)])
        for attempt in [finished, job(build, 8), job(build, 9, .failed)] {
            let replay = try store.apply(attempt, now: 4)
            #expect(!replay)
        }
        store.tick(now: 300)
        #expect(store.records[build]?.activity == finished)
        #expect(store.records[build]?.isLost == false)
        let repeated = store.takeAlerts()
        #expect(repeated.isEmpty)
    }

    @Test func orderingIdentityAndFreshness() throws {
        var store = try running(build)
        let sameID = ActivityKey(source: "files", id: build.id)
        try store.apply(job(sameID), now: 6)
        #expect(store.records.count == 2)
        let withGap = try store.apply(job(build, 5, progress: 1), now: 5)
        #expect(withGap)
        #expect(store.records[build]?.activity.state == .running)
        let stale = try store.apply(job(build, 3, .succeeded), now: 20)
        let duplicate = try store.apply(job(build, 5, progress: 1), now: 31)
        #expect(!stale && !duplicate)
        #expect(throws: WireError.changedStart) {
            try store.apply(job(build, 6, offset: 0.001), now: 33)
        }
        store.tick(now: 34.999)
        #expect(store.records[build]?.isLost == false)
        store.tick(now: 35)
        #expect(store.records[build]?.isLost == true)
        #expect(store.records[build]?.activity.progress == 1)
        #expect(store.records[sameID]?.isLost == false)
        let alerts = store.takeAlerts()
        #expect(alerts.isEmpty)
    }

    @Test func groupSnapshotAndOutsiders() throws {
        var store = try running(build, install)
        let partial = store.startGroup([build])
        let missing = store.startGroup([build, copy])
        let started = store.startGroup([build, install])
        try store.apply(job(copy), now: 2)
        let replaced = store.startGroup([install, copy])
        #expect(!partial && !missing && started && !replaced)
        let outside = job(copy, 2, .succeeded)
        try store.apply(outside, now: 5)
        let alerts = store.takeAlerts()
        #expect(alerts == [.succeeded(outside)])
        #expect(store.group?.members == [build, install])
        #expect(store.group?.readyCount == 0)
        store.dismissGroup()
        #expect(store.group == nil)
        #expect(store.records[build]?.activity.state == .running)
        let alreadyDone = store.startGroup([build, copy])
        #expect(!alreadyDone)
        let solo = job(build, 2, .succeeded)
        try store.apply(solo, now: 8)
        let individual = store.takeAlerts()
        #expect(individual == [.succeeded(solo)])
    }

    @Test(arguments: [false, true])
    func successInEitherOrder(reverse: Bool) throws {
        var store = try running(build, install, copy)
        let started = store.startGroup([build, install, copy])
        #expect(started)
        let order = reverse ? [install, build, copy] : [build, install, copy]
        for (index, key) in order.enumerated() {
            let update = job(key, 2, .succeeded)
            try store.apply(update, now: 1)
            try store.apply(update, now: 2)
            try store.apply(job(key, 3, .succeeded), now: 3)
            #expect(store.group?.readyCount == index + 1)
            #expect(store.group?.isReady == (index == 2))
            let alerts = store.takeAlerts()
            #expect(alerts == (index == 2 ? [.allReady(3)] : []))
        }
    }

    @Test(arguments: [ActivityState.failed, .cancelled])
    func blockedGroup(outcome: ActivityState) throws {
        var store = try running(build, install)
        store.startGroup([build, install])
        let result = job(build, 2, outcome)
        try store.apply(result, now: 4)
        let initial = store.takeAlerts()
        #expect(initial == (outcome == .failed ? [.failed(result)] : []))
        #expect(store.group?.hasFailure == (outcome == .failed))
        #expect(store.group?.hasCancellation == (outcome == .cancelled))
        #expect(store.records[install]?.activity.state == .running)
        try store.apply(result, now: 5)
        try store.apply(job(build, 3, .succeeded), now: 6)
        try store.apply(job(install, 2, .succeeded), now: 7)
        let additional = store.takeAlerts()
        let group = try #require(store.group)
        #expect(additional == [.groupIncomplete(group, failedJob: nil)])
        #expect(store.group?.readyCount == 1)
        #expect(store.group?.isReady == false)
        let retry = ActivityKey(source: "cli", id: UUID().uuidString.lowercased())
        try store.apply(job(retry), now: 8)
        #expect(store.group?.members.contains(retry) == false)
    }

    @Test(arguments: [true, false])
    func lostAndRecovery(resumeFirst: Bool) throws {
        var store = try running(build, install)
        store.startGroup([build, install])
        try store.apply(job(install, 2, .succeeded), now: 7)
        // Caller deliberately advances only awake time after a long wall-clock sleep.
        store.tick(now: 29)
        #expect(store.group?.hasLost == false)
        store.tick(now: 30)
        try store.apply(job(build), now: 31)
        #expect(store.group?.hasLost == true)
        #expect(store.group?.isReady == false)
        let beforeRecovery = store.takeAlerts()
        let lost = try #require(store.group)
        #expect(beforeRecovery == [.groupIncomplete(lost, failedJob: nil)])
        if resumeFirst {
            try store.apply(job(build, 2), now: 32)
            #expect(store.group?.hasLost == false)
            #expect(store.group?.isReady == false)
        }
        try store.apply(job(build, 4, .succeeded), now: 33)
        #expect(store.group?.hasLost == false)
        #expect(store.group?.isReady == true)
        let alerts = store.takeAlerts()
        #expect(alerts == [.allReady(2)])
    }

    @Test func dismissAndReplay() throws {
        var store = try running(build, install, copy)
        store.tick(now: 31)
        let lost = store.startGroup([build, install])
        #expect(!lost)
        try store.apply(job(build, 2), now: 32)
        try store.apply(job(install, 2), now: 32)
        store.dismiss(build)
        let dismissed = store.startGroup([build, install])
        #expect(!dismissed)
        try store.apply(job(build, 3, .succeeded), now: 33)
        try store.apply(job(build, 3, .succeeded), now: 34)
        #expect(store.records[build] == nil)
        let reopened = try store.apply(job(build, 4), now: 34)
        #expect(!reopened)
        let alerts = store.takeAlerts()
        #expect(alerts.isEmpty)
        store = HubStore()
        #expect(store.records.isEmpty && store.group == nil)
    }

    @Test func finalFailureProducesOneCombinedAlert() throws {
        var store = try running(build, install)
        store.startGroup([build, install])
        try store.apply(job(build, 2, .succeeded), now: 1)
        let failure = job(install, 2, .failed)
        try store.apply(failure, now: 2)
        try store.apply(failure, now: 3)
        store.tick(now: 500)
        let group = try #require(store.group)
        #expect(group.failedCount == 1 && group.readyCount == 1)
        let delivered = store.takeAlerts()
        #expect(delivered == [.groupIncomplete(group, failedJob: failure)])
    }

    @Test func oneIncompleteAlertPerGroupAcrossReconnects() throws {
        var store = try running(build, install, copy)
        store.startGroup([build, install, copy])
        try store.apply(job(copy, 2, .cancelled), now: 3)
        try store.apply(job(build, 2), now: 8)
        store.tick(now: 30)
        #expect(store.group?.isSettled == false)
        let early = store.takeAlerts()
        #expect(early.isEmpty)
        store.tick(now: 38)
        let group = try #require(store.group)
        #expect(group.isSettled && group.lostCount == 2 && group.cancelledCount == 1)
        let first = store.takeAlerts()
        #expect(first == [.groupIncomplete(group, failedJob: nil)])
        try store.apply(job(build, 3), now: 39)
        store.tick(now: 69)
        let repeated = store.takeAlerts()
        #expect(repeated.isEmpty)

        store.dismissGroup()
        try store.apply(job(build, 4), now: 75)
        try store.apply(job(install, 2), now: 75)
        store.startGroup([build, install])
        store.tick(now: 105)
        let second = try #require(store.group)
        let again = store.takeAlerts()
        #expect(again == [.groupIncomplete(second, failedJob: nil)])
        try store.apply(job(install, 3, .succeeded), now: 107)
        try store.apply(job(build, 5, .succeeded), now: 109)
        try store.apply(job(build, 6, .succeeded), now: 110)
        let recovered = store.takeAlerts()
        #expect(recovered == [.allReady(2)])
    }

    @Test func localTurnsCannotBeSubmittedAsJobsOrImpersonatedByThem() throws {
        var store = try running(build)
        let turn = ActivityKey.agentTurn(try #require(UUID(uuidString: build.id)))
        let malformed = ActivityKey(source: turn.source, id: "wrong")
        #expect(turn.isAgentTurn && !Wire.validSource(turn.source))
        #expect(throws: WireError.invalidActivity) { try store.apply(job(turn), now: 1) }
        let single = store.startGroup([], agentTurns: [turn])
        let invalid = store.startGroup([build], agentTurns: [malformed])
        let external = store.startGroup([], agentTurns: [turn, build])
        let wrongTable = store.startGroup([build, turn])
        let stale = store.startGroup([copy], agentTurns: [turn])
        #expect(!single && !invalid && !external && !wrongTable && !stale)
        let started = store.startGroup([build], agentTurns: [turn])
        #expect(started && store.group?.members == [build, turn])
        #expect(store.records.count == 1 && store.records[turn] == nil)
        let outsiders = store.settleAgentTurns([build: .failed, turn: .running, .agentTurn(UUID()): .cancelled])
        #expect(!outsiders && store.group?.agentStates == [turn: .running])
        store.dismissGroup()
        let late = store.settleAgentTurns([turn: .succeeded])
        #expect(!late && store.group == nil && store.hasLiveJobs)
        let alerts = store.takeAlerts()
        #expect(alerts.isEmpty)
    }

    @Test func agentOnlyBatchSettlesOnceWithoutJobLivenessOrRecords() throws {
        var store = HubStore()
        let a = ActivityKey.agentTurn(UUID()), b = ActivityKey.agentTurn(UUID())
        let started = store.startGroup([], agentTurns: [a, b])
        #expect(started && !store.hasLiveJobs && store.records.isEmpty)
        store.tick(now: 600)
        #expect(store.group?.lostCount == 0 && store.group?.isSettled == false)
        let settled = store.settleAgentTurns([a: .failed, b: .cancelled])
        let retry = store.settleAgentTurns([a: .succeeded, b: .running])
        let group = try #require(store.group)
        #expect(settled && !retry && group.isSettled && !group.isReady)
        #expect(group.failedCount == 1 && group.cancelledCount == 1)
        let alerts = store.takeAlerts()
        #expect(alerts == [.groupIncomplete(group, failedJob: nil)])
        #expect(!store.hasLiveJobs && store.records.isEmpty)
    }

    @Test func groupKeepsTurnResultThroughJobLossAndRecovery() throws {
        var store = try running(build)
        let turn = ActivityKey.agentTurn(UUID())
        store.startGroup([build], agentTurns: [turn])
        let settled = store.settleAgentTurns([turn: .succeeded])
        #expect(settled && store.group?.readyCount == 1)
        store.tick(now: HubStore.lostAfter)
        let group = try #require(store.group)
        #expect(group.lostCount == 1 && group.readyCount == 1)
        let incomplete = store.takeAlerts()
        #expect(incomplete == [.groupIncomplete(group, failedJob: nil)])
        try store.apply(job(build, 2, .succeeded), now: 31)
        let replay = store.settleAgentTurns([turn: .succeeded])
        #expect(!replay && store.group?.isReady == true)
        let alerts = store.takeAlerts()
        #expect(alerts == [.allReady(2)])
    }

    @Test func compactedIdentitiesStayFinalForEntireSession() throws {
        var store = HubStore()
        let oldest = job(build, 2, .succeeded)
        try store.apply(oldest, now: 0)
        store.dismiss(build)
        for i in 1...2000 {
            let key = ActivityKey(source: "cli", id: UUID().uuidString.lowercased())
            try store.apply(job(key, 1, .cancelled), now: Double(i))
            store.dismiss(key)
        }
        #expect(store.records.isEmpty)
        store.tick(now: 90_000)
        for attempt in [oldest, job(build, 99), job(build, 100, .failed)] {
            let applied = try store.apply(attempt, now: 90_000)
            #expect(!applied)
        }
        #expect(throws: WireError.changedStart) {
            try store.apply(job(build, 101, offset: 1), now: 90_000)
        }
        let alerts = store.takeAlerts()
        #expect(alerts == [.succeeded(oldest)])
        #expect(store.records.isEmpty && !store.hasLiveJobs)
        let other = ActivityKey(source: "files", id: build.id)
        try store.apply(job(other), now: 90_001)
        #expect(store.records[other] != nil)
    }

    @Test func dismissedLostJobCanReconnectAndExpireSilently() throws {
        var store = try running(build)
        store.tick(now: 30)
        store.dismiss(build)
        let replay = try store.apply(job(build), now: 32)
        #expect(!replay && !store.hasLiveJobs)
        try store.apply(job(build, 2), now: 33)
        #expect(store.hasLiveJobs && store.records.isEmpty)
        let lost = store.tick(now: 63)
        #expect(lost && !store.hasLiveJobs)
        try store.apply(job(build, 3, .failed), now: 64)
        let reopened = try store.apply(job(build, 4), now: 65)
        #expect(!reopened && store.records.isEmpty)
        let alerts = store.takeAlerts()
        #expect(alerts.isEmpty)
    }
}
