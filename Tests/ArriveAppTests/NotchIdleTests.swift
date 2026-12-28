#if DEBUG
import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

/// Run alone on a notched display with the pointer clear of the notch.
/// Measures this AppKit host's callbacks. It cannot count compositor frames.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_IDLE"] == "1"))
@MainActor func compactNotchIdleMinute() async throws {
    _ = NSApplication.shared
    let suite = "ArriveIdle-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let model = HubModel(defaults: defaults)
    let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
    let presenter = NotchPanelPresenter(model: model, trackMouse: false)
    defer {
        presenter.refresh(summary: Summary(model), visible: false)
        model.stop()
        defaults.removePersistentDomain(forName: suite)
    }

    let id = UUID().uuidString.lowercased()
    let started = Date()
    func heartbeat(_ sequence: Int) throws {
        let applied = try model.accept(Activity(source: "cli", id: id, seq: sequence,
            title: "make", state: .running, startedAt: started, updatedAt: Date()))
        try #require(applied)
        presenter.refresh(summary: Summary(model), visible: model.showNotch)
    }
    let stopwatchOnly = ProcessInfo.processInfo.environment["ARRIVE_IDLE_STOPWATCH"] == "1"
    if stopwatchOnly {
        model.startStopwatch()
        presenter.refresh(summary: Summary(model), visible: true)
        try #require(model.stopwatch?.isRunning == true && model.store.records.isEmpty)
    } else { try heartbeat(1) }
    let summary = Summary(model)
    let window = try #require(NSApp.windows.first {
        !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
    }, "A notched display is required to measure the compact panel.")
    let host = try #require(window.contentView as? NotchHostingView)
    let screen = try #require(window.screen)
    let compact = try #require(NotchPlacement(screen: screen))
    try await Task.sleep(for: .milliseconds(500))

    // Positive control only. AppKit must service an explicit invalidation
    // before a quiet interval can be considered evidence of zero redraws.
    let initialDraws = host.drawCount, initialLayouts = host.layoutCount
    host.needsDisplay = true
    host.needsLayout = true
    try await Task.sleep(for: .milliseconds(750))
    let draws = host.drawCount, layouts = host.layoutCount
    print("Compact control — draws \(draws - initialDraws), layouts \(layouts - initialLayouts)")
    try #require(draws > initialDraws)
    try #require(layouts > initialLayouts)
    let frame = window.frame
    try #require(frame == compact.windowFrame && window.ignoresMouseEvents)

    // Use the CLI cadence and awake time. No display, layout or snapshot
    // requests during this interval. Keep the app's normal one-second timer.
    let clock = SuspendingClock()
    let start = clock.now
    for index in 1...7 {
        try await clock.sleep(until: start.advanced(by: .seconds(8 * index)))
        if !stopwatchOnly { try heartbeat(index + 1) }
        try #require(Summary(model) == summary)
        try #require(window.contentView === host)
        try #require(window.isVisible && window.frame == frame)
    }
    try await clock.sleep(until: start.advanced(by: .seconds(60)))
    let elapsed = start.duration(to: clock.now)
    let redraws = host.drawCount - draws, relayouts = host.layoutCount - layouts
    if stopwatchOnly {
        #expect(model.stopwatch?.elapsed(at: .now) ?? 0 >= 60)
        #expect(model.store.records.isEmpty && !model.hasWorkForIdleSleep)
    }
    print("Compact idle — \(elapsed), \(stopwatchOnly ? "stopwatch only" : "7 heartbeats"), \(redraws) draws, \(relayouts) layouts")
    #expect(elapsed >= .seconds(60))
    #expect(window.contentView === host)
    #expect(window.isVisible && window.frame == frame)
    #expect(redraws == 0)
    #expect(relayouts == 0)
}
#endif
