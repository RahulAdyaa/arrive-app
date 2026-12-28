import AppKit
import HubCore
import Testing
@testable import Arrive

@MainActor
struct StopwatchNotchTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "StopwatchPeek-" + UUID().uuidString)!,
                                 clock: { 0 })
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @discardableResult
    private func add(_ title: String, source: String = "cli", state: ActivityState = .running,
                     replacing prior: Activity? = nil) throws -> Activity {
        let job = Activity(source: source, id: prior?.id ?? UUID().uuidString.lowercased(),
                           seq: (prior?.seq ?? 0) + 1, title: title, state: state,
                           eta: source == "arrive.timer" ? now.addingTimeInterval(240) : nil,
                           startedAt: now.addingTimeInterval(-127), updatedAt: now)
        try #require(try model.accept(job))
        return job
    }

    @Test func stopwatchHasNoJobCountOrSelectionAndOnlyTicksWhileRunning() throws {
        defer { model.stop() }
        model.startStopwatch(at: now.addingTimeInterval(-754))
        let active = NotchPeek(model: model)
        #expect(active.rows.count == 1 && active.more == 0)
        #expect(active.counts.isEmpty && active.running == 0)
        #expect(active.selection.isEmpty && !active.canWait)
        #expect(active.needsClock)
        #expect(model.store.records.isEmpty)
        let row = try #require(active.rows.first)
        #expect(row.id.clockSymbol == "stopwatch")
        #expect(row.value(at: now) == "12:34")
        #expect(row.value(at: now.addingTimeInterval(1)) == "12:35")
        model.toggleStopwatch(at: now)
        let paused = NotchPeek(model: model)
        #expect(!paused.needsClock)
        #expect(paused.rows.first?.value(at: now.addingTimeInterval(60)) == "12:34")
        model.resetStopwatch()
        #expect(NotchPeek(model: model).rows.isEmpty)
    }

    @Test func watchFollowsPendingClocksAndRespectsTheThreeRowLimit() throws {
        defer { model.stop() }
        model.startStopwatch(at: now)
        let done = try add("Archive", state: .succeeded)
        let timer = try add("Break", source: "arrive.timer")
        let mixed = NotchPeek(model: model)
        try #require(mixed.rows.count == 3)
        #expect(mixed.rows.first?.id == timer.key)
        #expect(mixed.rows[1].stopwatch != nil)
        #expect(mixed.rows.last?.id == done.key)

        let first = try add("Compile")
        let withJob = NotchPeek(model: model)
        #expect(withJob.rows.prefix(2).map(\.id) == [first.key, timer.key])
        #expect(withJob.rows.last?.stopwatch != nil)
        #expect(withJob.more == 1 && withJob.selection == [first.key])
        let second = try add("Test")
        model.waitForSelection()
        try add("Compile", state: .succeeded, replacing: first)
        let grouped = NotchPeek(model: model)
        #expect(grouped.group?.members == [first.key, second.key])
        #expect(grouped.rows.count == 3 && grouped.more == 2)
        #expect(grouped.rows.last?.id == timer.key)
        #expect(grouped.rows.allSatisfy { $0.stopwatch == nil })
    }

    @Test func hoverShowsTheWatchBesideOneJob() throws {
        _ = NSApplication.shared
        defer { model.stop() }
        model.startStopwatch(at: now.addingTimeInterval(-754))
        try add("Export video")
        for state in ["running", "paused"] {
            if state == "paused" { model.toggleStopwatch(at: now) }
            let peek = NotchPeek(model: model)
            #expect(peek.headerCounts.map(\.label) == ["1 running"])
            #expect(!peek.canWait && peek.rows.count == 2)
            for dark in [false, true] {
                let name = "stopwatch-hover-\(state)-\(dark ? "dark" : "light")"
                try PeekCardRenderTests().render(peek, summary: Summary(model), dark: dark, name: name,
                                                 date: now, outputKey: "ARRIVE_STOPWATCH_SHOTS")
            }
        }
    }
}
