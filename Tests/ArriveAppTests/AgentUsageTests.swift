import ArriveIPC
import Foundation
import Testing
import os
@testable import Arrive

@MainActor
struct AgentUsageTests {
    private final class Clock {
        var time = Date(timeIntervalSince1970: 1_700_000_000)
        var uptime: Double = 0
        func advance(_ seconds: TimeInterval) {
            time.addTimeInterval(seconds)
            uptime += seconds
        }
    }

    @Test func hoverShowsOneFigureAndTheWeekOnlyWhenItIsNearlyGone() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func line(_ short: Double?, _ week: Double?) throws -> String {
            let sample = try #require(UsageSnapshot(
                fiveHour: short.flatMap { UsageWindow(usedPercent: $0, resetsAt: now + 3600) },
                weekly: week.flatMap { UsageWindow(usedPercent: $0, resetsAt: now + 86_400) }))
            return try #require(AgentUsageRow(.claude, sample: sample, received: now, now: now)).hoverLine
        }
        let hour = (now + 3600).formatted(.dateTime.hour().minute())
        let day = (now + 86_400).formatted(.dateTime.weekday().hour().minute())
        // In the digits and with the decimal sign of this Mac's region.
        func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...1))) }
        #expect(try line(62, 71) == "Claude \(number(62))% · resets \(hour)")
        #expect(try line(62, 90) == "Claude \(number(62))% · resets \(hour)")
        #expect(try line(62, 90.5) == "Claude week \(number(90.5))% · resets \(day)")
        #expect(try line(95, 94) == "Claude week \(number(94))% · resets \(day)")
        #expect(try line(nil, 75) == "Claude week \(number(75))% · resets \(day)")
    }

    @Test func thresholdsArePerProviderAndResetWithoutChiming() throws {
        let clock = Clock()
        let usage = AgentUsage(now: { clock.time }, read: { nil })
        defer { usage.stop() }
        var events = [NotchEvent]()
        usage.onWarning = { events.append($0) }
        let start = clock.time
        func sample(_ short: Double, _ week: Double) -> UsageSnapshot? {
            UsageSnapshot(fiveHour: UsageWindow(usedPercent: short, resetsAt: start + 3600),
                          weekly: UsageWindow(usedPercent: week, resetsAt: start + 7200))
        }
        usage.receive(.claude, sample(94, 93))
        #expect(usage.rows.isEmpty && events.isEmpty)
        usage.configure([.claude, .codex])
        usage.receive(.claude, sample(90, 70))
        #expect(usage.rows.count == 1 && usage.rows.first?.weekly == nil && events.isEmpty)
        usage.receive(.claude, sample(90.5, 70.5))
        let event = try #require(events.first)
        #expect(event.kind == .usage && event.hold == 2 && !event.important && event.pill == nil)
        #expect(usage.stillCurrent(event) && usage.rows.first?.weekly != nil)
        usage.receive(.claude, sample(99, 78))
        usage.receive(.claude, sample(89, 78))
        usage.receive(.claude, sample(97, 80))
        #expect(events.count == 1)
        usage.receive(.claude, sample(98, 96))
        #expect(events.count == 2 && events.last?.weekly == true)
        usage.receive(.codex, sample(91, 94))
        usage.receive(.codex, sample(92, 96))
        #expect(events.count == 3 && usage.rows.map(\.provider) == [.codex, .claude])
        usage.configure([.claude])
        #expect(usage.rows.count == 1 && usage.rows.first?.received == start)
        clock.advance(3600)
        usage.tick()
        #expect(!usage.stillCurrent(event) && usage.rows.first?.fiveHour == nil)
        #expect(usage.rows.first?.weekly?.usedPercent == 96)
        clock.advance(3600)
        usage.tick()
        #expect(usage.rows.isEmpty)
        usage.receive(.claude, UsageSnapshot(fiveHour: UsageWindow(usedPercent: 93, resetsAt: clock.time + 120), weekly: nil))
        #expect(events.count == 4)
        usage.receive(.claude, nil)
        #expect(usage.rows.isEmpty)
    }

    @Test func idleCodexExpiresButDatedClaudeValueLastsUntilReset() throws {
        let clock = Clock()
        let usage = AgentUsage(now: { clock.time }, read: { nil })
        defer { usage.stop() }
        usage.configure([.codex, .claude])
        let sample = UsageSnapshot(fiveHour: UsageWindow(usedPercent: 69, resetsAt: clock.time + 900),
                                   weekly: UsageWindow(usedPercent: 70, resetsAt: clock.time + 3600))
        usage.receive(.codex, sample)
        usage.receive(.claude, sample)
        clock.advance(299)
        usage.tick()
        #expect(usage.rows.count == 2)
        clock.advance(1)
        usage.tick()
        let last = try #require(usage.rows.first)
        #expect(usage.rows.count == 1 && last.provider == .claude)
        #expect(last.detail.contains("as of") && last.received == clock.time - 300)
        clock.advance(600)
        usage.tick()
        #expect(usage.rows.isEmpty)
    }

    @Test func pollingIsDemandDrivenRateLimitedAndStopsOnSleep() async throws {
        let clock = Clock()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let usage = AgentUsage(now: { clock.time }, uptime: { clock.uptime }) {
            calls.withLock { $0 += 1 }
            return nil
        }
        defer { usage.stop() }
        func check(_ expected: Int) async throws {
            for _ in 0..<10 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(15))
            #expect(calls.withLock { $0 } == expected)
        }
        usage.setVisible(.hover, true)
        try await check(0)
        usage.setVisible(.hover, false)
        usage.configure([.codex])
        try await check(0)
        usage.setVisible(.hover, true)
        try await check(1)
        usage.setVisible(.details, true)
        usage.setVisible(.hover, false)
        clock.advance(299)
        usage.tick()
        try await check(1)
        clock.advance(1)
        usage.tick()
        try await check(2)
        usage.setVisible(.details, false)
        clock.advance(400)
        usage.tick()
        try await check(2)
        usage.setWorking(true)
        try await check(3)
        usage.setAsleep(true)
        clock.advance(600)
        usage.tick()
        try await check(3)
        usage.setAsleep(false)
        try await check(4)
        usage.configure([])
        clock.advance(301)
        usage.tick()
        try await check(4)
    }

    @Test func lateReplyCannotRepopulateAfterCloseOrDisconnect() async throws {
        for disconnect in [true, false] {
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let usage = AgentUsage(read: {
                calls.withLock { $0 += 1 }
                try? await Task.sleep(for: .seconds(2))
                return UsageSnapshot(fiveHour: UsageWindow(usedPercent: 98, resetsAt: Date() + 10), weekly: nil)
            })
            usage.configure([.codex])
            usage.setVisible(.hover, true)
            for _ in 0..<50 where calls.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(4)) }
            try #require(calls.withLock { $0 } == 1)
            if disconnect { usage.configure([]) } else { usage.setVisible(.hover, false) }
            try await Task.sleep(for: .milliseconds(25))
            #expect(usage.rows.isEmpty)
            usage.stop()
        }
    }
}
