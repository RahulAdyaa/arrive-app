import Foundation
import HubCore
import Testing
@testable import Arrive

@MainActor
struct CompactStatusTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "CompactStatus-" + UUID().uuidString)!)

    @discardableResult
    private func send(_ state: ActivityState, progress: Double? = nil, after previous: Activity? = nil) throws -> Activity {
        let now = Date()
        let job = Activity(source: "cli", id: previous?.id ?? UUID().uuidString.lowercased(),
                           seq: (previous?.seq ?? 0) + 1, title: "make", state: state, progress: progress,
                           startedAt: previous?.startedAt ?? now, updatedAt: now)
        try model.accept(job)
        return job
    }

    @Test func terminalCountsFollowTheIconInBothOrders() throws {
        defer { model.stop() }
        let first = try send(.cancelled)
        try send(.succeeded)
        try send(.succeeded)
        let ready = Summary(model)
        #expect(ready.status == .succeeded)
        #expect(ready.count == "2")
        #expect(ready.label == "2 ready, 1 cancelled")

        try send(.cancelled)
        model.dismiss([first.key])
        let cancelled = Summary(model)
        #expect(cancelled.status == .cancelled)
        #expect(cancelled.count == "1")
        #expect(cancelled.label == "1 cancelled, 2 ready")
        #expect(cancelled.fraction == nil)
    }

    @Test func unknownIsDifferentFromZeroAndMeasuredProgress() throws {
        defer { model.stop() }
        let unknown = try send(.running)
        #expect(Summary(model).fraction == nil)
        #expect(Summary(model).label == "1 running")
        #expect(Checkpoint(state: .running, progress: nil).symbol == "circle.dotted")

        var previous = unknown
        for value in [0.0, 0.24, 1.0] {
            previous = try send(.running, progress: value, after: previous)
            let measured = Summary(model)
            #expect(measured.status == .running)
            #expect(measured.fraction == value)
            #expect(measured.label == "1 running, \(Int(value * 100))%")
            #expect(Checkpoint(state: .running, progress: value).symbol == JobStatus.running.symbol)
        }

        try send(.running, progress: 0.5)
        #expect(Summary(model).fraction == nil)
        #expect(Summary(model).label == "2 running")
    }

    @Test func groupCountsUseExplicitSuccessesAndPreserveFailurePriority() throws {
        defer { model.stop() }
        let first = try send(.running, progress: 1)
        let second = try send(.running)
        let third = try send(.running)
        model.waitForSelection()
        #expect(Summary(model).count == "0/3")
        try send(.succeeded, after: first)
        try send(.cancelled, after: second)
        let cancelled = Summary(model)
        #expect(cancelled.status == .cancelled)
        #expect(cancelled.count == "1/3")
        #expect(cancelled.label == "A job was cancelled, 1 of 3 ready")
        try send(.failed, after: third)
        let failed = Summary(model)
        #expect(failed.status == .failed)
        #expect(failed.count == "1")
        #expect(failed.label == "1 failed, 1 of 3 ready in group")
    }
}
