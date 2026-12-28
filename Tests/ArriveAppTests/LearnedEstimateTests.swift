import ArriveIPC
import Foundation
import HubCore
import Testing
@testable import Arrive

@MainActor
struct LearnedEstimateTests {
    private final class Clock { var seconds: TimeInterval = 0 }
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private let clock = Clock()
    private let paths: HubPaths
    private let model: HubModel
    private let suite = "arrive-learning-" + UUID().uuidString

    init() throws {
        paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        let defaults = try #require(UserDefaults(suiteName: suite))
        model = HubModel(defaults: defaults, clock: { [clock] in clock.seconds })
        model.paths = paths
    }

    private func cleanup() {
        model.stop()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: paths.directory)
    }

    @discardableResult
    private func send(_ state: ActivityState = .running, after seconds: Double = 0,
                      prior: Activity? = nil, source: String = "cli", project: String? = "/one",
                      progress: Double? = nil, eta: Date? = nil, began: Date? = nil) throws -> Activity {
        let start = prior?.startedAt ?? began ?? self.start
        let job = Activity(source: prior?.source ?? source, id: prior?.id ?? UUID().uuidString.lowercased(),
                           seq: (prior?.seq ?? 0) + 1, title: "make", state: state, progress: progress, eta: eta,
                           startedAt: start, updatedAt: start.addingTimeInterval(seconds))
        var context: RunContext?
        if prior == nil, let project {
            context = RunContext(key: job.key, command: job.title, directory: project, paths: paths)
            try #require(context != nil)
        }
        defer { context?.close() }
        let accepted = try model.accept(job)
        try #require(accepted)
        return job
    }

    private func row(_ job: Activity) throws -> JobPresentation {
        JobPresentation(try #require(model.store.records[job.key]), model: model)
    }

    @Test func learnsOnlyAcceptedSuccessesAndRespectsProjectAndSource() throws {
        defer { cleanup() }
        try send(.failed, after: 1)
        try send(.cancelled, after: 2)
        let first = try send(.succeeded, after: 360)
        let replay = try model.accept(first)
        #expect(!replay)
        try send(.succeeded, after: 200, source: "cli.zsh")
        let parallel = try send()
        let third = try send()
        #expect(try row(third).usualDuration == nil)
        model.waitForSelection()
        model.toggleGroupAlerts()
        try send(.succeeded, after: 500, prior: third)
        #expect(try row(parallel).usualDuration == nil)
        let fourth = try send(source: "cli.zsh")
        let prediction = try row(fourth)
        let now = start.addingTimeInterval(300)
        #expect(prediction.detailParts(at: now) == ["Running", "Usually 6 min", "About 1 min left", "zsh"])
        #expect(prediction.value(at: now) == "About 1 min left")
        #expect(prediction.value(at: start.addingTimeInterval(359.9)) == "About 1 sec left")
        #expect(prediction.value(at: start.addingTimeInterval(360)) == "Taking longer than usual")
        #expect(prediction.eta == nil && prediction.progress == nil)
        #expect(try row(send(project: "/two")).usualDuration == nil)
        #expect(try row(send(project: nil)).usualDuration == nil)
        #expect(try row(send(source: "external", project: nil)).usualDuration == nil)
        for outcome in [ActivityState.failed, .cancelled, .succeeded] {
            let job = try send()
            try send(outcome, after: 360, prior: job)
            #expect(try row(job).usualDuration == nil)
        }
    }

    @Test func lossRecoveryDismissalAndProducerDataTakePrecedence() throws {
        defer { cleanup() }
        for _ in 1...3 { try send(.succeeded, after: 60) }
        let lost = try send()
        let hidden = try send()
        clock.seconds = 31
        model.tick()
        #expect(try row(lost).status == .lost)
        #expect(try row(lost).estimate(at: start) == nil)
        model.dismiss([hidden.key])
        try send(.succeeded, after: 200, prior: hidden)
        #expect(model.store.records[hidden.key] == nil)
        let resumed = try send(after: 32, prior: lost)
        #expect(try row(resumed).usualDuration == 60)
        let measured = try send(after: 33, prior: resumed, progress: 0)
        #expect(try row(measured).usualDuration == nil)
        #expect(try row(measured).value(at: start) == "0%")
        let explicit = try send(eta: start.addingTimeInterval(8))
        #expect(try row(explicit).value(at: start) == "~8s left")
        #expect(try row(explicit).value(at: start.addingTimeInterval(9)) == "9s")
        try send(.succeeded, after: 200, prior: explicit)
        try send(.succeeded, after: 200, prior: measured)
        try send(.succeeded, after: 90)
        // Only the three baseline samples and the 90s run may count.
        #expect(try row(send()).usualDuration == 60)
    }

    @Test func sleepDiscardsSpanningRunsAndLateFirstSnapshots() throws {
        defer { cleanup() }
        for _ in 1...2 { try send(.succeeded, after: 10) }
        let active = try send()
        model.willSleep()
        try send(.succeeded, after: 900)
        let wake = start.addingTimeInterval(3600)
        model.didWake(at: wake)
        try send(.succeeded, after: 3615, prior: active)
        try send(.succeeded, after: 3620) // first seen after wake
        let next = try send(began: wake.addingTimeInterval(1))
        #expect(try row(next).usualDuration == nil)
        try send(.succeeded, after: 10, prior: next)
        let learned = try send(began: wake.addingTimeInterval(12))
        #expect(try row(learned).usualDuration == 10)
        model.willSleep()
        model.didWake(at: wake.addingTimeInterval(999))
        #expect(try row(learned).usualDuration == nil)
        #expect(model.active.contains(learned.key))
    }

    @Test func clearingForgetsLivePredictionsAndPendingSaves() throws {
        defer { cleanup() }
        for _ in 1...3 { try send(.succeeded, after: 10) }
        let active = try send()
        #expect(NotchPeek(model: model).rows.first?.usualDuration == 10)
        model.clearTimeEstimates()
        #expect(NotchPeek(model: model).rows.first?.usualDuration == nil)
        #expect(model.notice?.contains("cleared") == true)
        let update = try send(after: 8, prior: active)
        try send(.succeeded, after: 11, prior: update)
        model.paths = paths
        #expect(DurationHistory(paths: paths).isEmpty)
        for _ in 1...3 { try send(.succeeded, after: 15) }
        #expect(try row(send()).usualDuration == 15)
    }
}
