import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct ClockEntryTests {
    @Test func validatesHoursMinutesSecondsAndLabels() {
        #expect(ClockEntry.presets == [5, 10, 25])
        #expect(ClockEntry.seconds(hours: "", minutes: "01", seconds: "") == 60)
        // Digits as typed on an Arabic, Hindi or Japanese keyboard.
        #expect(ClockEntry.seconds(hours: "", minutes: "١٠", seconds: "") == 600)
        #expect(ClockEntry.seconds(hours: "१", minutes: "５", seconds: "") == 3_900)
        #expect(ClockEntry.seconds(hours: "", minutes: "½", seconds: "") == nil)
        #expect(ClockEntry.seconds(hours: "2", minutes: "59", seconds: "01") == 10_741)
        #expect(ClockEntry.seconds(hours: "0", minutes: "", seconds: "00") == nil)
        #expect(ClockEntry.seconds(hours: "0", minutes: "-1", seconds: "10") == nil)
        #expect(ClockEntry.seconds(hours: "0", minutes: "1", seconds: "60") == nil)
        #expect(ClockEntry.seconds(hours: "0", minutes: "60", seconds: "") == nil)
        #expect(ClockEntry.seconds(hours: String(Int.max), minutes: "1", seconds: "") == nil)
        #expect(ClockEntry.label("Lunch\nwith friends") == "Lunch with friends")
        #expect(ClockEntry.label(String(repeating: "🎵", count: 45)).count == 40)
    }

    @Test func clockSheetsAndDetailsFit() throws {
        _ = NSApplication.shared
        let suite = "ArriveClockEntry-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }

        func render<V: View>(_ view: V, name: String, width: CGFloat) throws {
            for dark in [false, true] {
                let host = NSHostingView(rootView: view
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.displayScale, 2)
                    .background(Color(nsColor: .windowBackgroundColor)))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                #expect(size.width == width)
                #expect(size.height > 44 && size.height <= 480)
                guard let folder = ProcessInfo.processInfo.environment["ARRIVE_CLOCK_SHOTS"] else { continue }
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
                let file = name + (dark ? "-dark.png" : "-light.png")
                try png.write(to: url.appendingPathComponent(file), options: .withoutOverwriting)
            }
        }
        for kind in [ClockEntry.timer, .alarm] {
            try render(ClockEntrySheet(entry: kind, model: model), name: kind.rawValue + "-entry", width: 360)
        }
        var now = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22,
                                                                          hour: 11, minute: 15)))
        let engine = ClockEngine(paths: nil, now: { now }, automatic: false)
        try model.installClocks(engine, play: {})
        func details(_ name: String, width: CGFloat) throws {
            let panel = ActivityPanel(model: model, limit: CGSize(width: width, height: 480),
                                      close: {}, solid: true, snapshotDate: now)
            try render(panel, name: name, width: width)
        }
        try ClockEntry.startTimer(seconds: 600, label: "", model: model)
        try model.startAlarm(hour: 12, minute: 0, label: "Lunch")
        #expect(model.runningJobCount == 0)
        #expect(model.selected.isEmpty)
        now.addTimeInterval(175)
        engine.tick()
        try details("clock-details", width: 360)
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                  title: "make", state: .running, startedAt: now, updatedAt: now))
        try details("clock-with-job", width: 360)
        try details("clock-narrow", width: 320)
        now.addTimeInterval(426)
        engine.tick()
        #expect(model.ringing?.title == "10 min timer")
        try details("clock-ringing", width: 360)
        model.stopRinging()
        #expect(model.ringing == nil)
    }
}
