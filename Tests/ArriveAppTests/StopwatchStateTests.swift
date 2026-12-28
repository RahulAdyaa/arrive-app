import ArriveIPC
import Foundation
import Testing
@testable import Arrive

@MainActor
struct StopwatchStateTests {
    private func make(_ paths: HubPaths) -> HubModel {
        let defaults = UserDefaults(suiteName: "ArriveWatch-" + UUID().uuidString)!
        let model = HubModel(defaults: defaults)
        model.paths = paths
        model.onAlert = { _ in Issue.record("Stopwatch issued a job alert") }
        model.onEvent = { _ in Issue.record("Stopwatch issued an event") }
        return model
    }

    @Test func sleepRelaunchPauseAndResetStayOutsideTheHub() throws {
        let root = URL(fileURLWithPath: "/private/tmp/arrive-watch-" + UUID().uuidString)
        let paths = try HubPaths(directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("stopwatch-v1.json")
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = make(paths)
        first.startStopwatch(at: now)
        now.addTimeInterval(10)
        first.startStopwatch(at: now) // Cannot replace a running interval.
        first.willSleep()
        now.addTimeInterval(600)
        first.didWake(at: now)
        #expect(first.stopwatch?.elapsed(at: now) == 610)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        first.stop()

        now.addTimeInterval(130)
        let second = make(paths)
        #expect(second.stopwatch?.elapsed(at: now) == 740)
        second.toggleStopwatch(at: now)
        now.addTimeInterval(600)
        #expect(second.stopwatch?.elapsed(at: now) == 740)
        #expect(second.stopwatch?.isRunning == false)
        second.stop()

        let third = make(paths)
        #expect(third.stopwatch?.elapsed(at: now) == 740)
        #expect(third.stopwatch?.isRunning == false)
        third.toggleStopwatch(at: now)
        now.addTimeInterval(6)
        #expect(third.stopwatch?.elapsed(at: now) == 746)
        #expect(third.runningJobCount == 0 && third.active.isEmpty && third.selected.isEmpty)
        #expect(third.store.records.isEmpty && third.store.group == nil && third.quitWarning == nil)
        #expect(!third.hasWorkForIdleSleep && !third.preventingIdleSleep)
        let row = try #require(NotchPeek(model: third).rows.first)
        #expect(row.value(at: now) == "12:26")
        third.resetStopwatch()
        #expect(third.stopwatch == nil && !FileManager.default.fileExists(atPath: file.path))
        third.stop()

        let last = make(paths)
        #expect(last.stopwatch == nil && NotchPeek(model: last).rows.isEmpty)
        last.stop()
    }

    @Test func refusesUnsafeStopwatchState() throws {
        let root = URL(fileURLWithPath: "/private/tmp/arrive-watch-" + UUID().uuidString)
        let paths = try HubPaths(directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("other")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("stopwatch-v1.json"),
                                                  withDestinationURL: target)
        let model = make(paths)
        defer { model.stop() }
        model.startStopwatch()
        #expect(model.stopwatch == nil && model.notice != nil)
        #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
    }
}
