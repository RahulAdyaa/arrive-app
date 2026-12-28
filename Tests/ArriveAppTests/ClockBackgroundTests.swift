import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// Exercise the same handler as the custom timer sheet, in an inactive
/// process. Observe the first sound request without making a test audible.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_CLOCK_BACKGROUND"] == "1"))
@MainActor func backgroundMenuDeadlines() async throws {
    let app = NSApplication.shared
    let root = URL(fileURLWithPath: "/private/tmp/arrive-deadlines-" + UUID().uuidString)
    let paths = try HubPaths(directory: root)
    let defaults = try #require(UserDefaults(suiteName: "ArriveDeadline-" + UUID().uuidString))
    let model = HubModel(defaults: defaults)
    let engine = ClockEngine(paths: paths)
    defer { model.stop(); try? FileManager.default.removeItem(at: root) }
    var rings = [Date]()
    try model.installClocks(engine, play: { rings.append(.now) })
    var active = app.isActive
    let wallStart = Date()
    let awakeStart = ProcessInfo.processInfo.systemUptime
    for seconds in [60, 900] {
        try ClockEntry.startTimer(seconds: seconds, label: "", model: model)
    }
    let pending = engine.pending
    for item in pending {
        let delay = item.end.timeIntervalSinceNow
        if delay > 0.25 { try await Task.sleep(for: .seconds(delay - 0.25)) }
        // Resume the main run loop after lid sleep before checking delivery.
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while rings.isEmpty && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
        }
        active = active || app.isActive
        let time = try #require(rings.first)
        let offset = time.timeIntervalSince(item.end)
        print("Menu timer \(item.title) · sound requested \(offset) s after end · active \(active)")
        let slept = time.timeIntervalSince(wallStart) - (ProcessInfo.processInfo.systemUptime - awakeStart)
        if slept > 1 && offset > 1 {
            print("Sleep crossed the deadline. Checking the wake note separately from awake timing.")
            #expect(model.ringing?.subtitle == "Was set for " + ClockText.time(item.end))
        } else {
            #expect((0...1).contains(offset))
        }
        #expect(!active)
        #expect(model.ringing?.key == item.key)
        model.stopRinging()
        rings.removeAll()
    }
}
