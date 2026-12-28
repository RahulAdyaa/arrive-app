import HubCore
import Testing
@testable import Arrive

@MainActor
struct HoverTests {
    private let running = NotchEvent(kind: .running, title: "make", subtitle: "About 1 min left", progress: 0.5)
    private let done = NotchEvent(kind: .done, title: "make", subtitle: "Finished in 1m 08s")
    private let failed = NotchEvent(kind: .failed, title: "npm", subtitle: "Failed after 10s")
    private let ready = NotchEvent(kind: .ready, title: "Both ready", subtitle: "make · npm", segments: [true, true])

    private func waitFor(_ state: NotchHover.State, on hover: NotchHover) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while hover.state != state && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(hover.state == state)
    }

    @Test func passThroughAndResetCancelIntent() async throws {
        let hover = NotchHover()
        var changes = 0
        hover.onChange = { changes += 1 }
        hover.pointer(inside: true)
        hover.pointer(inside: false)
        try await Task.sleep(for: .milliseconds(220))
        #expect(hover.state == .compact)
        hover.pointer(inside: true)
        hover.reset()
        try await Task.sleep(for: .milliseconds(220))
        #expect(hover.state == .compact)
        #expect(changes == 0)
    }

    @Test func movementDoesNotRestartDwellOrGrace() async throws {
        let hover = NotchHover()
        var transitions: [ContinuousClock.Instant] = []
        hover.onChange = { transitions.append(.now) }
        let entered = ContinuousClock.now
        while hover.state == .compact && .now < entered.advanced(by: .seconds(2)) {
            hover.pointer(inside: true)
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(hover.state == .peek)
        #expect(try #require(transitions.first) - entered >= .milliseconds(100))
        hover.pointer(inside: false)
        hover.pointer(inside: true)
        try await Task.sleep(for: .milliseconds(320))
        #expect(hover.state == .peek)
        #expect(transitions.count == 1)

        let left = ContinuousClock.now
        while hover.state == .peek && .now < left.advanced(by: .seconds(2)) {
            hover.pointer(inside: false)
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(hover.state == .compact)
        #expect(transitions.count == 2)
        #expect(try #require(transitions.last) - left >= .milliseconds(250))
    }

    @Test func burstMorphsWithoutClosingUntilTheLastHoldEnds() async throws {
        let hover = NotchHover(speed: 20)
        var states: [NotchHover.State] = []
        hover.onChange = { [weak hover] in
            if let hover { states.append(hover.state) }
        }
        let started = ContinuousClock.now
        hover.enqueue(running)
        #expect(hover.hasIntent && hover.state == .compact)
        try await waitFor(.stretch(running), on: hover)
        hover.enqueue(done)
        hover.enqueue(ready)
        #expect(ContinuousClock.now - started >= .milliseconds(100))
        // A slow spring must not consume the hold time.
        try await Task.sleep(for: .milliseconds(140))
        #expect(hover.event == running)
        let settled = ContinuousClock.now
        hover.motionFinished()
        try await waitFor(.compact, on: hover)
        #expect(ContinuousClock.now - settled >= .milliseconds(425))
        #expect(states == [.stretch(running), .stretch(ready), .stretch(done), .compact])
        hover.motionFinished()
        #expect(!hover.busy)
    }

    @Test func queueKeepsThreeAndPrioritizesFailuresAndGroups() async throws {
        let hover = NotchHover()
        let build = NotchEvent(kind: .running, title: "build", subtitle: "Running", progress: 0.25)
        let stopped = NotchEvent(kind: .stopped, title: "Group stopped", subtitle: "1 of 2 ready",
                                 segments: [true, false])
        hover.enqueue(running)
        try await waitFor(.stretch(running), on: hover)
        hover.enqueue(done)
        hover.enqueue(failed)
        hover.enqueue(build)
        hover.enqueue(ready)
        #expect(hover.queue == [failed, ready, build])
        hover.enqueue(stopped)
        hover.enqueue(done)
        #expect(hover.queue == [failed, ready, stopped])
        #expect(hover.event == running)
        hover.reset()
        #expect(!hover.busy && hover.queue.isEmpty)
    }

    @Test func failureGoesNextWithoutInterruptingTheVisibleHold() async throws {
        let hover = NotchHover()
        hover.enqueue(done)
        try await waitFor(.stretch(done), on: hover)
        let updates = [0.25, 0.5, 0.75].map { progress in
            NotchEvent(kind: .running, title: "build", subtitle: "Running",
                       key: ActivityKey(source: "cli", id: String(progress)), progress: progress)
        }
        for update in updates { hover.enqueue(update) }
        hover.enqueue(failed)
        #expect(hover.event == done)
        #expect(hover.queue == [failed, updates[1], updates[2]])
        hover.advance()
        #expect(hover.event == failed)
        #expect(hover.queue == [updates[1], updates[2]])
    }

    @Test func failureTakesOverWarmupAndKeepsUnrelatedProgress() async throws {
        let hover = NotchHover()
        var prepared: [NotchEvent] = []
        var intents: [Bool] = []
        hover.onPrepare = { prepared.append($0) }
        hover.onIntent = { intents.append($0) }
        hover.enqueue(running)
        hover.enqueue(done)
        hover.enqueue(failed)
        hover.enqueue(ready)
        #expect(prepared == [running, failed])
        #expect(intents == [true])
        try await waitFor(.stretch(failed), on: hover)
        #expect(hover.queue == [ready, running, done])
    }

    @Test func allImportantOverflowEvictsOldestSuccessThenCountsExtraFailures() async throws {
        let hover = NotchHover()
        let laterReady = NotchEvent(kind: .ready, title: "All ready", subtitle: "3 of 3")
        let second = NotchEvent(kind: .failed, title: "make", subtitle: "Failed")
        let third = NotchEvent(kind: .failed, title: "build", subtitle: "Failed")
        hover.enqueue(running)
        try await waitFor(.stretch(running), on: hover)
        for event in [failed, ready, laterReady, second] { hover.enqueue(event) }
        #expect(hover.queue == [failed, laterReady, second])
        hover.enqueue(third)
        #expect(hover.queue == [failed, second, third])
        hover.enqueue(ready)
        #expect(hover.queue == [failed, second, third])
        for index in 4...10 {
            hover.enqueue(NotchEvent(kind: .failed, title: "job \(index)", subtitle: "Failed", hasLog: true))
            #expect(hover.queue.count == 3)
            #expect(Array(hover.queue.prefix(2)) == [failed, second])
            #expect(hover.queue.last?.failureCount == index - 2)
        }
        hover.advance()
        #expect(hover.event == failed)
        hover.advance()
        #expect(hover.event == second)
        hover.advance()
        #expect(hover.event?.kind == .failed && hover.event?.title == "8 jobs failed")
        #expect(hover.event?.pill == nil && hover.queue.isEmpty)
    }

    @Test func pointerHoldsStretchAndDwellTransfersToRows() async throws {
        let hover = NotchHover(speed: 100)
        hover.enqueue(ready)
        try await waitFor(.stretch(ready), on: hover)
        hover.motionFinished()
        hover.enqueue(failed)
        // The 40 ms accelerated hold would expire before the 100 ms dwell.
        let entered = ContinuousClock.now
        hover.pointer(inside: true)
        hover.advance()
        #expect(hover.event == ready)
        try await waitFor(.peek, on: hover)
        #expect(ContinuousClock.now - entered >= .milliseconds(100))
        #expect(hover.queue == [failed])
        hover.motionFinished()
        hover.pointer(inside: false)
        try await waitFor(.compact, on: hover)
        try await Task.sleep(for: .milliseconds(140))
        #expect(hover.event == nil && hover.queue == [failed])
        hover.motionFinished()
        try await waitFor(.stretch(failed), on: hover)
    }

    @Test func passThroughResumesHoldAndResetCancelsWarmup() async throws {
        let hover = NotchHover(speed: 20)
        hover.enqueue(ready)
        hover.reset()
        try await Task.sleep(for: .milliseconds(180))
        #expect(!hover.busy && hover.state == .compact)
        hover.enqueue(done)
        try await waitFor(.stretch(done), on: hover)
        hover.motionFinished()
        hover.pointer(inside: true)
        hover.pointer(inside: false)
        try await waitFor(.compact, on: hover)
        hover.motionFinished()
        #expect(!hover.busy)
        hover.pointer(inside: true)
        try await waitFor(.peek, on: hover)
    }

    @Test func pendingMilestonesCoalescePerJobAndYieldToOutcomes() async throws {
        let hover = NotchHover()
        let key = ActivityKey(source: "cli", id: "build")
        func milestone(_ progress: Double) -> NotchEvent {
            NotchEvent(kind: .running, title: "make", subtitle: "Running", key: key, progress: progress)
        }
        let failure = NotchEvent(kind: .failed, title: "make", subtitle: "Failed", key: key)
        let partial = NotchEvent(kind: .group, title: "Wait for all", subtitle: "1 ready", segments: [true, false])
        hover.enqueue(done)
        try await waitFor(.stretch(done), on: hover)
        hover.enqueue(milestone(0.25))
        hover.enqueue(failed)
        hover.enqueue(milestone(0.5))
        hover.enqueue(milestone(0.75))
        #expect(hover.queue == [failed, milestone(0.75)])
        hover.enqueue(partial)
        hover.enqueue(failure)
        hover.enqueue(ready)
        #expect(hover.queue == [failed, failure, ready])
        #expect(hover.event == done)

        hover.reset()
        var prepared: [NotchEvent] = []
        hover.onPrepare = { prepared.append($0) }
        hover.enqueue(milestone(0))
        hover.enqueue(milestone(0.25))
        hover.enqueue(failure)
        #expect(prepared == [milestone(0), milestone(0.25), failure])
        #expect(hover.event == nil)
        try await waitFor(.stretch(failure), on: hover)
        #expect(hover.queue.isEmpty)
    }

    @Test func invalidatedWarmupAndHandoffsSkipStaleSnapshots() async throws {
        let hover = NotchHover()
        var intent: [Bool] = []
        hover.onIntent = { intent.append($0) }
        hover.enqueue(running)
        hover.canPresent = { $0.kind != .running }
        #expect(hover.busy)
        for _ in 0..<300 where hover.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!hover.busy && hover.state == .compact)
        #expect(intent == [true, false])

        hover.enqueue(running)
        hover.enqueue(done)
        try await waitFor(.stretch(done), on: hover)
        hover.motionFinished()
        hover.enqueue(running)
        hover.enqueue(failed)
        hover.advance()
        #expect(hover.event == failed && hover.queue.isEmpty)
        hover.enqueue(running)
        hover.advance()
        hover.motionFinished()
        #expect(hover.state == .compact && !hover.busy)
    }

    @Test func pendingTransitionDoesNotRetainController() {
        weak var released: NotchHover?
        do {
            let hover = NotchHover()
            released = hover
            hover.enqueue(ready)
        }
        #expect(released == nil)
    }
}
