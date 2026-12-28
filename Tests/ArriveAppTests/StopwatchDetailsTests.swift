import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct StopwatchDetailsTests {
    @Test func stopwatchFitsAloneAndBetweenPendingAndFinishedJobs() throws {
        _ = NSApplication.shared
        let suite = "ArriveStopwatchDetails-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        let now = Date()
        try model.installClocks(ClockEngine(paths: nil, now: { now }, automatic: false), play: {})
        model.startStopwatch(at: now.addingTimeInterval(-3825))
        #expect(model.visible.isEmpty && model.stopwatchInsertionIndex == 0)
        #expect(model.stopwatch?.elapsed(at: now) == 3825)
        try render(model, at: now, name: "running", width: 360)
        model.toggleStopwatch(at: now)
        #expect(model.stopwatch?.isRunning == false)
        try render(model, at: now.addingTimeInterval(5), name: "paused", width: 320)

        model.toggleStopwatch(at: now.addingTimeInterval(5))
        #expect(model.stopwatch?.isRunning == true)
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                  title: "make", state: .succeeded,
                                  startedAt: now.addingTimeInterval(-41), updatedAt: now))
        try model.startTimer(seconds: 300)
        #expect(model.stopwatchInsertionIndex == 1)
        #expect(model.visible.map(\.activity.source) == ["arrive.timer", "cli"])
        try render(model, at: now.addingTimeInterval(15), name: "mixed", width: 360)

        model.resetStopwatch()
        #expect(model.stopwatch == nil)
        for _ in 1..<ClockEngine.limit { try model.startTimer(seconds: 600) }
        model.startStopwatch(at: now)
        #expect(model.stopwatch?.isRunning == true)
        #expect(model.clockCount == ClockEngine.limit)
        #expect(model.stopwatchInsertionIndex == ClockEngine.limit)
        #expect(model.selected.isEmpty && model.runningJobCount == 0)
    }

    private func render(_ model: HubModel, at date: Date, name: String, width: CGFloat) throws {
        for dark in [false, true] {
            let host = NSHostingView(rootView:
                ActivityPanel(model: model, limit: CGSize(width: width, height: 480),
                              close: {}, solid: true, snapshotDate: date)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.displayScale, 2))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let size = host.fittingSize
            #expect(size.width == width)
            #expect(size.height > 44 && size.height <= 480)
            guard let folder = ProcessInfo.processInfo.environment["ARRIVE_STOPWATCH_SHOTS"] else { continue }
            try #require(folder.hasPrefix("/"))
            let url = URL(fileURLWithPath: folder, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let panel = FloatingPanel(shadow: false)
            panel.appearance = host.appearance
            panel.setContentSize(size)
            panel.contentView = host
            defer { panel.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
                pixelsWide: Int(2 * host.bounds.width), pixelsHigh: Int(2 * host.bounds.height),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            let file = "stopwatch-details-\(name)-\(dark ? "dark" : "light").png"
            try png.write(to: url.appendingPathComponent(file), options: .withoutOverwriting)
        }
    }
}
