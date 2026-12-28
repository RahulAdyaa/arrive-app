import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

@MainActor
struct ClockIntegrationTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "ArriveClock-" + UUID().uuidString)!)

    @Test func clocksHaveTheirOwnRingsAndNoMilestones() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = ClockEngine(paths: nil, now: { now }, automatic: false)
        var plays = 0, events = [NotchEvent](), alerts = [HubAlert]()
        model.onEvent = { events.append($0) }
        model.onAlert = { alerts.append($0) }
        try model.installClocks(engine, play: { plays += 1 })
        defer { model.stop() }
        let alarm = try engine.alarm(hour: 17, minute: 0)
        #expect(!model.hasWorkForIdleSleep)
        #expect(model.quitWarning?.contains("Your alarm") == true)
        let first = try engine.timer(seconds: 60, label: "Coffee")
        let second = try engine.timer(seconds: 60, label: "Break")
        #expect(model.hasWorkForIdleSleep)
        #expect(model.clockCount == 3 && model.runningJobCount == 0)
        #expect(model.selected.isEmpty && Summary(model).count == "")
        #expect(model.clockNotification(first).title == "Timer done")
        #expect(model.clockNotification(alarm).title == "Alarm")
        #expect(model.clockNotification(first).sound == nil)
        #expect(model.clockNotification(alarm).sound == nil)
        model.cancelClock(alarm.key)
        for i in 1...3 {
            now.addTimeInterval(15)
            engine.tick()
            let record = try #require(model.store.records[first.key])
            let progress = Double(i) / 4
            #expect(record.activity.progress == progress)
            let row = JobPresentation(record, model: model)
            #expect(row.progress(at: now) == progress)
            #expect(row.value(at: now) == ClockText.digits(60 - Double(i) * 15))
            #expect(model.ringing == nil)
            #expect(events.isEmpty && alerts.isEmpty && plays == 0)
        }
        now.addTimeInterval(15)
        engine.tick()
        #expect(plays == 1 && alerts.isEmpty)
        #expect(!model.hasWorkForIdleSleep && model.quitWarning == nil)
        let shown = try #require(model.ringing)
        model.stopRinging()
        let next = try #require(model.ringing)
        #expect(plays == 2)
        #expect(Set([shown.key, next.key]) == [first.key, second.key])
        model.dismiss([next.key])
        #expect(model.ringing == nil)
        #expect(model.visible.allSatisfy { $0.activity.key != next.key })
    }

    @Test func alarmRequiresAnExplicitSelectionEvenAfterDismissingAGroup() throws {
        var now = Date()
        let engine = ClockEngine(paths: nil, now: { now }, automatic: false)
        try model.installClocks(engine, play: {})
        defer { model.stop() }
        let alarm = try engine.alarm(hour: 14, minute: 15)
        for name in ["make", "sleep"] {
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                      title: name, state: .running, startedAt: now, updatedAt: now))
        }
        let jobs = NotchPeek(model: model).selection
        #expect(jobs.count == 2 && !jobs.contains(alarm.key))
        model.waitForJobs(jobs)
        #expect(model.store.group?.members == jobs)
        model.dismissGroup()
        #expect(!model.selected.contains(alarm.key))
        model.toggleJob(alarm.key)
        model.waitForSelection()
        #expect(model.inGroup(alarm.key))
        model.dismissGroup()
        #expect(!model.selected.contains(alarm.key))
        engine.willSleep()
        now = alarm.end.addingTimeInterval(127)
        engine.didWake()
        #expect(model.ringing?.subtitle == "Was set for " + ClockText.time(alarm.end))
        #expect(model.ringing?.headline == "Alarm")
        model.stopRinging()
        engine.tick()
        #expect(model.ringing == nil)
    }

    @Test func alarmKeepsTheTimeBelowTheCamera() throws {
        var now = Date()
        let engine = ClockEngine(paths: nil, now: { now }, automatic: false)
        try model.installClocks(engine, play: {})
        defer { model.stop() }
        let alarm = try engine.alarm(hour: 22, minute: 30, label: "Evening walk")
        now = alarm.end
        engine.tick()
        let ring = try #require(model.ringing)
        let event = NotchEvent(ring: ring)
        #expect(event.text == "Alarm")
        #expect(event.title == "Evening walk")
        #expect(event.subtitle == ClockText.time(alarm.end))
    }

    @Test func delayedTickCannotLoseOrSelectALocalAlarm() throws {
        var elapsed = 0.0
        let test = HubModel(defaults: UserDefaults(suiteName: "ArriveClock-" + UUID().uuidString)!,
                            clock: { elapsed })
        defer { test.stop() }
        let engine = ClockEngine(paths: nil, automatic: false)
        try test.installClocks(engine, play: {})
        let alarm = try engine.alarm(hour: 19, minute: 0)
        elapsed = 35
        test.tick()
        #expect(test.active.contains(alarm.key))
        engine.tick()
        #expect(!test.selected.contains(alarm.key))
    }

    @Test func expiredOnRelaunchIsSilentAndReportsOriginalTime() throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-expired-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        var now = Date()
        let first = ClockEngine(paths: paths, now: { now }, automatic: false)
        let item = try first.timer(seconds: 60)
        first.stop()
        now.addTimeInterval(7200)
        let next = ClockEngine(paths: paths, now: { now }, automatic: false)
        try model.installClocks(next, play: { Issue.record("Expired timer made a sound") })
        defer { model.stop() }
        let record = try #require(model.store.records[item.key])
        #expect(record.activity.state == .cancelled)
        #expect(JobPresentation(record, model: model).value(at: now) == "Missed at " + ClockText.time(item.end))
        #expect(model.clockCount == 0 && model.ringing == nil)
    }

    @Test(arguments: [true, false])
    func waitsForRealCLIInBothOrders(timerFirst: Bool) async throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-group-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var now = Date()
        var alerts = [HubAlert]()
        var plays = 0
        let engine = ClockEngine(paths: paths, now: { now }, automatic: false)
        let server = HubServer(paths: paths) { job in
            try DispatchQueue.main.sync { try model.accept(job) }
        }
        try server.start()
        defer { model.stop(); server.stop() }
        try model.installClocks(engine, play: { plays += 1 })
        model.onAlert = { alerts.append($0) }
        try ClockEntry.startTimer(seconds: 60, label: "", model: model)
        let item = try #require(engine.pending.first)
        let cli = Process()
        cli.executableURL = root.appendingPathComponent(".build/debug/arrivectl")
        cli.arguments = ["run", "/bin/sleep", "1"]
        cli.environment = ["ARRIVE_HOME": paths.directory.path, "ARRIVE_DISABLE_LEARNING": "1", "PATH": "/usr/bin:/bin"]
        try cli.run()
        defer { if cli.isRunning { cli.terminate() } }
        for _ in 0..<150 where model.runningJobCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.runningJobCount == 1)
        model.toggleJob(item.key)
        let peek = NotchPeek(model: model)
        try #require(peek.canWait)
        model.waitForJobs(peek.selection)
        try #require(model.store.group?.members.count == 2)
        if timerFirst {
            now.addTimeInterval(60)
            engine.tick()
            #expect(alerts.isEmpty && model.ringing?.key == item.key)
            model.stopRinging()
        }
        for _ in 0..<320 where cli.isRunning || model.runningJobCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!cli.isRunning && cli.terminationStatus == 0)
        if !timerFirst {
            #expect(alerts.isEmpty && model.store.group?.readyCount == 1)
            now.addTimeInterval(60)
            engine.tick()
            #expect(model.ringing?.key == item.key)
        }
        #expect(model.store.group?.isReady == true)
        #expect(plays == 1 && alerts == [.allReady(2)])
    }
}
