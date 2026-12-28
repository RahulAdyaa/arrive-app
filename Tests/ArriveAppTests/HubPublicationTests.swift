import Combine
import Foundation
import HubCore
import Testing
@testable import Arrive

@MainActor
struct HubPublicationTests {
    private let id = UUID().uuidString.lowercased()
    private let start = Date()

    private func job(_ seq: Int, progress: Double? = nil, state: ActivityState = .running) -> Activity {
        Activity(source: "cli", id: id, seq: seq, title: "build", state: state,
                 progress: progress, startedAt: start, updatedAt: start.addingTimeInterval(Double(seq)))
    }

    private func awaitPublication(_ delivered: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !delivered() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(delivered())
    }

    @Test func heartbeatExtendsLivenessWithoutRefreshingViews() async throws {
        var uptime: TimeInterval = 0
        let defaults = try #require(UserDefaults(suiteName: "ArrivePublication-" + id))
        let model = HubModel(defaults: defaults, clock: { uptime })
        defer { model.stop() }
        var publications = 0, refreshes = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        model.onChange = { refreshes += 1 }
        try model.accept(job(1))
        try await awaitPublication { publications > 0 && refreshes > 0 }
        try #require(publications == 1 && refreshes == 1)

        uptime = 20
        let pulse = job(2)
        try model.accept(pulse)
        uptime = HubStore.lostAfter
        model.tick()
        try await Task.sleep(for: .milliseconds(100))
        #expect(publications == 1 && refreshes == 1)
        #expect(model.store.records[pulse.key]?.receivedAt == 20)
        #expect(model.active == [pulse.key])

        uptime += 20
        model.tick()
        #expect(model.visible.first?.isLost == true)
        try await awaitPublication { publications > 1 }
        let beforeReconnect = publications
        try model.accept(job(3))
        try await awaitPublication { publications > beforeReconnect }
        #expect(publications == beforeReconnect + 1)
        #expect(model.visible.first?.isLost == false)
        #expect(model.active == [pulse.key])
    }

    @Test func progressBurstPublishesOnceAndFailureAlertsImmediately() async throws {
        let defaults = try #require(UserDefaults(suiteName: "ArrivePublication-" + id))
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var alerts = [HubAlert]()
        model.onAlert = { alerts.append($0) }
        var publications = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        try model.accept(job(1))
        try await awaitPublication { publications > 0 }
        publications = 0

        for seq in 2...9 { try model.accept(job(seq, progress: Double(seq) / 10)) }
        #expect(model.visible.first?.activity.progress == 0.9)
        try await awaitPublication { publications > 0 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(publications == 1)

        try model.accept(job(10, progress: 0.95))
        let failure = job(11, state: .failed)
        try model.accept(failure)
        #expect(alerts == [.failed(failure)])
        #expect(model.visible.first?.activity == failure)
    }
}
