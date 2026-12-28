import ArriveIPC
import Darwin
import Foundation
import HubCore
import Testing
@testable import Arrive

@MainActor
private final class ClockFixture {
    var date = Date(timeIntervalSince1970: 1_735_689_600) // 1 Jan 2025, 00:00 UTC
    var zone = TimeZone(secondsFromGMT: 0)!
    var snapshots: [HubCore.Activity] = []
    var deliveries: [ClockDelivery] = []

    func engine(paths: HubPaths? = nil) -> ClockEngine {
        let engine = ClockEngine(paths: paths, now: { self.date }, calendar: {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = self.zone
            return calendar
        }, automatic: false)
        engine.onSnapshot = { _, job, delivery in
            self.snapshots.append(job)
            self.deliveries.append(delivery)
        }
        return engine
    }
}

@MainActor
struct ClockEngineTests {
    @Test func validatesItemsAndFreesCapacityAfterCancel() throws {
        let fixture = ClockFixture()
        let engine = fixture.engine()
        #expect(throws: ClockError.self) { try engine.timer(seconds: 0) }
        #expect(throws: ClockError.self) { try engine.alarm(hour: 24, minute: 0) }
        #expect(throws: ClockError.self) { try engine.alarm(hour: 7, minute: -1) }
        #expect(throws: ClockError.self) { try engine.timer(seconds: 10, label: "two\nlines") }
        #expect(throws: ClockError.self) {
            try engine.timer(seconds: 10, label: String(repeating: "a", count: 41))
        }
        let alarm = try engine.alarm(hour: 7, minute: 0)
        #expect(alarm.title == "Alarm")
        #expect(fixture.snapshots.last?.source == "arrive.alarm")
        #expect(fixture.snapshots.last?.progress == nil)
        #expect(fixture.snapshots.last?.eta == alarm.end)
        #expect(try engine.timer(seconds: 600).title == "10 min timer")
        #expect(try engine.timer(seconds: 60, label: "  Tea  ").title == "Tea")
        try engine.timer(seconds: 180)
        try engine.timer(seconds: 120, label: String(repeating: "A", count: 40))
        #expect(throws: ClockError.self) { try engine.timer(seconds: 30) }
        #expect(engine.pending.map(\.end) == engine.pending.map(\.end).sorted())
        #expect(engine.pending.count == 5)
        try engine.cancel(id: alarm.id)
        try engine.cancel(id: alarm.id)
        #expect(fixture.snapshots.filter { $0.state == .cancelled }.map(\.id) == [alarm.id])
        #expect(fixture.snapshots.last?.eta == nil)
        try engine.timer(seconds: 300)
        #expect(engine.pending.count == 5)
    }

    @Test func wallClockSnapshotsRemainValidWhenTimeMovesBackwardAndForward() throws {
        let fixture = ClockFixture()
        let engine = fixture.engine()
        let item = try engine.timer(seconds: 600)
        let offsets = [-300, 150, 300, 450, 605, 606]
        for offset in offsets {
            fixture.date = item.start.addingTimeInterval(Double(offset))
            engine.tick()
        }
        #expect(engine.pending.isEmpty)
        #expect(fixture.snapshots.map(\.progress) == [0, 0, 0.25, 0.5, 0.75, 1])
        #expect(fixture.snapshots.allSatisfy { $0.source == "arrive.timer" && $0.id == item.id })
        #expect(fixture.snapshots.allSatisfy { $0.startedAt == item.start && $0.updatedAt >= item.start })
        #expect(fixture.snapshots.dropLast().allSatisfy { $0.eta == item.end && $0.state == .running })
        #expect(fixture.snapshots.last?.state == .succeeded)
        #expect(fixture.snapshots.last?.eta == nil)
        var store = HubStore()
        for (i, job) in fixture.snapshots.enumerated() {
            let applied = try store.apply(job, now: Double(i))
            #expect(applied)
        }
    }

    @Test func wakeDeliversBothDueItemsOnceAndRefreshesFutureOnes() throws {
        let fixture = ClockFixture()
        let engine = fixture.engine()
        let first = try engine.alarm(hour: 0, minute: 1)
        let second = try engine.timer(seconds: 60)
        let third = try engine.timer(seconds: 120)
        engine.willSleep()
        fixture.date = first.end.addingTimeInterval(15)
        engine.tick()
        #expect(fixture.snapshots.count == 3)
        engine.didWake()
        engine.tick()
        #expect(engine.pending == [third])
        #expect(fixture.snapshots.filter { $0.state == .succeeded }.map(\.id) == [first.id, second.id])
        #expect(fixture.deliveries.filter { $0 == .wake }.count == 2)
        #expect(fixture.snapshots.last?.id == third.id)
        #expect(fixture.snapshots.last?.progress == 0.625)
    }

    @Test func alarmUsesNextLocalMinuteAndZoneChangesKeepTimersAbsolute() throws {
        let fixture = ClockFixture()
        let engine = fixture.engine()
        let midnight = try engine.alarm(hour: 0, minute: 0)
        #expect(midnight.end.timeIntervalSince(midnight.start) == 86_400)
        let alarm = try engine.alarm(hour: 7, minute: 0)
        let timer = try engine.timer(seconds: 43_200)
        fixture.zone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        engine.timeZoneChanged()
        #expect(engine.pending.first?.id == alarm.id)
        #expect(engine.pending.first?.end == fixture.date.addingTimeInterval(5_400))
        #expect(engine.pending.first?.start == alarm.start)
        #expect(engine.pending.contains(timer))
        #expect(fixture.snapshots.filter { $0.id == alarm.id }.last?.progress == nil)
        fixture.date.addTimeInterval(5_400)
        engine.tick()
        #expect(fixture.snapshots.filter { $0.state == .succeeded }.map(\.id) == [alarm.id])
    }

    @Test func relaunchRetainsIDsAndPrivateModeThenCancelsMissedItemsWithoutReplays() throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-clock-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let file = paths.directory.appendingPathComponent("clocks-v1.json")
        let fixture = ClockFixture()
        let initial = fixture.engine(paths: paths)
        let timer = try initial.timer(seconds: 60, label: "Break")
        let alarm = try initial.alarm(hour: 7, minute: 0)
        initial.stop()
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(info.st_nlink == 1 && info.st_uid == geteuid())

        fixture.date.addTimeInterval(30)
        let resumed = fixture.engine(paths: paths)
        try resumed.restore()
        try resumed.restore()
        #expect(resumed.pending == [timer, alarm])
        #expect(fixture.snapshots.count == 4)
        #expect(fixture.snapshots[2].progress == 0.5)
        resumed.stop()

        fixture.date.addTimeInterval(31)
        let missed = fixture.engine(paths: paths)
        try missed.restore()
        #expect(missed.pending == [alarm])
        #expect(fixture.snapshots[4].id == timer.id)
        #expect(fixture.snapshots[4].state == .cancelled)
        #expect(fixture.deliveries[4] == .missed)
        let last = fixture.engine(paths: paths)
        try last.restore()
        #expect(fixture.deliveries.filter { $0 == .missed }.count == 1)
        try last.cancel(id: alarm.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func damagedStateNotifiesOnceAndNewTimerSurvivesRelaunch() throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-clock-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let file = PrivateStateFile(directory: paths.directory, kind: .clocks)
        try file.write(Data("damaged".utf8))
        let fixture = ClockFixture()
        let engine = fixture.engine(paths: paths)
        let model = HubModel(defaults: UserDefaults(suiteName: "ArriveClock-" + UUID().uuidString)!)
        defer { model.stop() }
        try model.installClocks(engine, play: {})
        #expect(model.notice?.isEmpty == false)
        #expect(model.clockCount == 0 && model.ringing == nil && model.visible.isEmpty)
        #expect(try file.read(limit: 16_384) == nil)
        model.notice = nil
        try engine.restore()
        try model.startTimer(seconds: 60, label: "Break")
        let timer = try #require(engine.pending.first)
        #expect(model.notice == nil)
        let resumed = fixture.engine(paths: paths)
        try model.installClocks(resumed, play: {})
        #expect(resumed.pending == [timer])
        #expect(model.notice == nil)
    }

    @Test func invalidSavedClocksRecoverAsOneUnit() throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-clock-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let file = PrivateStateFile(directory: paths.directory, kind: .clocks)
        let timer = try ClockFixture().engine().timer(seconds: 60)
        let duplicate = try JSONEncoder().encode([timer, timer])
        let malformed = Data(#"[{"id":"bad","kind":"timer","title":"Test","start":0,"end":1}]"#.utf8)
        for bytes in [duplicate, malformed, Data(repeating: 0, count: 16_385)] {
            try file.write(bytes)
            let fixture = ClockFixture()
            let engine = fixture.engine(paths: paths)
            var notices = 0
            engine.onError = { error in
                #expect(error as? ClockError == .invalidFile)
                notices += 1
            }
            try engine.restore()
            #expect(fixture.snapshots.isEmpty && engine.pending.isEmpty)
            #expect(try file.read(limit: 16_384) == nil)
            try engine.alarm(hour: 7, minute: 0)
            #expect(notices == 1 && engine.pending.count == 1)
        }
    }

    @Test(arguments: ["permissions", "hardlink", "unsafeStaging"])
    func unsafeStorageCannotTriggerRecovery(_ fault: String) throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-clock-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let file = paths.directory.appendingPathComponent("clocks-v1.json")
        let bytes = Data("damaged".utf8)
        try PrivateStateFile(directory: paths.directory, kind: .clocks).write(bytes)
        switch fault {
        case "permissions":
            try #require(chmod(file.path, 0o644) == 0)
        case "hardlink":
            try FileManager.default.linkItem(at: file, to: paths.directory.appendingPathComponent("other"))
        default:
            let staging = paths.directory.appendingPathComponent(".clocks-v1.new")
            try FileManager.default.createSymbolicLink(at: staging, withDestinationURL: file)
        }
        let engine = ClockFixture().engine(paths: paths)
        var notices = 0
        engine.onError = { _ in notices += 1 }
        #expect(throws: HubError.self) { try engine.restore() }
        #expect(throws: HubError.self) { try engine.timer(seconds: 60) }
        #expect(notices == 0 && engine.pending.isEmpty)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func rejectsLinkedStateWithoutFollowingItOrLosingDueAlarms() throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-clock-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let file = paths.directory.appendingPathComponent("clocks-v1.json")
        let external = paths.directory.appendingPathComponent("external")
        let fixture = ClockFixture()
        let engine = fixture.engine(paths: paths)
        let alarm = try engine.alarm(hour: 0, minute: 1)
        try FileManager.default.moveItem(at: file, to: external)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: external)
        let bytes = try Data(contentsOf: external)
        #expect(throws: HubError.self) { try fixture.engine(paths: paths).restore() }
        #expect(throws: HubError.self) { try engine.cancel(id: alarm.id) }
        #expect(engine.pending == [alarm])
        var errors = 0
        engine.onError = { _ in errors += 1 }
        fixture.date = alarm.end
        engine.tick()
        engine.tick()
        #expect(errors == 1)
        #expect(fixture.snapshots.filter { $0.state == .succeeded }.map(\.id) == [alarm.id])
        #expect(try Data(contentsOf: external) == bytes)
    }
}
