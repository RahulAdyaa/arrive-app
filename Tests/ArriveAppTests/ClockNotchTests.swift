import AppKit
import HubCore
import Testing
@testable import Arrive

@MainActor
struct ClockNotchTests {
    private let timer = ClockRing(key: ActivityKey(source: "arrive.timer", id: "timer"),
                                  headline: "Done", title: "Focus session")
    private let alarm = ClockRing(key: ActivityKey(source: "arrive.alarm", id: "alarm"),
                                  headline: "Alarm", title: "Evening walk", subtitle: "10:30 PM")

    @Test func stopOwnsTheStretchUntilTheSoundQueueChanges() async throws {
        let hover = NotchHover(speed: 100)
        let group = NotchEvent(kind: .ready, title: "Both ready", subtitle: "Finished",
                               segments: [true, true])
        hover.enqueue(group)
        hover.setRing(timer)
        hover.motionFinished()
        hover.pointer(inside: true)
        hover.advance()
        try await Task.sleep(for: .milliseconds(180))
        #expect(hover.event == NotchEvent(ring: timer))
        #expect(hover.event?.text == "Done" && hover.event?.symbol == "timer")
        #expect(hover.event?.pill == "Stop" && hover.event?.hold == nil)
        #expect(!hover.hasIntent && hover.queue == [group])
        hover.setRing(alarm)
        #expect(hover.event?.symbol == "alarm" && hover.event?.text == "Alarm")
        #expect(hover.event?.subtitle == "10:30 PM")
        #expect(hover.queue == [group])
        hover.setRing(nil)
        #expect(hover.state == .compact)
        hover.motionFinished()
        for _ in 0..<100 where hover.event == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(hover.event == group)
        hover.reset()
    }

    @Test func pendingClocksAreOrderedAndExcludedFromCounts() throws {
        let defaults = try #require(UserDefaults(suiteName: "ClockNotch-" + UUID().uuidString))
        let model = HubModel(defaults: defaults, clock: { 0 })
        defer { model.stop() }
        let now = Date()
        @discardableResult
        func add(_ source: String, _ name: String, in seconds: TimeInterval? = nil,
                 state: ActivityState = .running) throws -> ActivityKey {
            let job = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1,
                               title: name, state: state, eta: seconds.map { now.addingTimeInterval($0) },
                               startedAt: now.addingTimeInterval(-60), updatedAt: now)
            try #require(try model.accept(job))
            return job.key
        }
        let alarm = try add("arrive.alarm", "Evening walk", in: 900)
        let timer = try add("arrive.timer", "Focus session", in: 300)
        let clocks = NotchPeek(model: model)
        #expect(clocks.rows.map(\.id) == [timer, alarm])
        #expect(clocks.running == 0 && clocks.counts.isEmpty)
        #expect(clocks.selection.isEmpty && !clocks.canWait)
        let first = try #require(clocks.rows.first)
        #expect(first.value(at: now) != first.value(at: now.addingTimeInterval(1)))
        let content = NotchButton.Content()
        content.snapshot = clocks
        content.isOpen = true
        #expect(!content.needsClock)
        content.settled = true
        #expect(content.needsClock)
        content.isOpen = false
        #expect(!content.needsClock)

        let running = try add("cli", "Build")
        try add("cli", "Export", state: .succeeded)
        let failed = try add("cli", "Unit tests", state: .failed)
        let mixed = NotchPeek(model: model)
        #expect(mixed.running == 1 && mixed.selection == [running])
        #expect(mixed.rows.map(\.id) == [failed, running, timer])
        #expect(mixed.more == 2)
        model.toggleJob(alarm)
        let selected = NotchPeek(model: model)
        #expect(selected.canWait && selected.selection == [running, alarm])
        model.waitForJobs(selected.selection)
        let grouped = NotchPeek(model: model)
        #expect(Set(grouped.rows.prefix(2).map(\.id)) == [running, alarm])
        #expect(grouped.rows.last?.id == failed)
    }

    @Test func clockSurfacesAndStopPill() throws {
        _ = NSApplication.shared
        let defaults = try #require(UserDefaults(suiteName: "ClockSurface-" + UUID().uuidString))
        let model = HubModel(defaults: defaults, clock: { 0 })
        defer { model.stop() }
        let now = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22,
                                                                          hour: 22, minute: 5, second: 14)))
        for (item, seconds) in [(timer, 308.0), (alarm, 1_486.0)] {
            let activity = Activity(source: item.key.source, id: UUID().uuidString.lowercased(),
                                    seq: 1, title: item.title, state: .running,
                                    eta: now.addingTimeInterval(seconds),
                                    startedAt: now.addingTimeInterval(-292), updatedAt: now)
            try #require(try model.accept(activity))
        }
        let end = now.addingTimeInterval(1_486)
        let twelve = ClockText.time(end, locale: Locale(identifier: "en_US@hours=h12"))
        let twentyFour = ClockText.time(end, locale: Locale(identifier: "en_GB@hours=h23"))
        #expect(twelve.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") == "10:30 PM")
        #expect(twentyFour == "22:30")
        func ringing(_ time: String, wake: Bool = false) -> ClockRing {
            ClockRing(key: alarm.key, headline: alarm.headline, title: alarm.title,
                      subtitle: wake ? "Was set for \(time)" : time)
        }
        let wings = NotchWings()
        #expect(wings.headlineInset == 10)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let width = (alarm.headline as NSString).size(withAttributes: [.font: font]).width
        #expect(width <= wings.right - 2 * wings.headlineInset)
        let views: [(String, ClockRing?)] = [
            ("pending", nil), ("timer", timer),
            ("alarm", ringing(twelve)), ("wake", ringing(twelve, wake: true)),
            ("alarm-24h", ringing(twentyFour)), ("wake-24h", ringing(twentyFour, wake: true))
        ]
        for dark in [false, true] {
            for (state, ring) in views {
                try render(model, at: now, dark: dark, state: state, ring: ring)
            }
        }
        for key in model.active { model.toggleJob(key) }
        model.waitForSelection()
        for dark in [false, true] {
            try render(model, at: now, dark: dark, state: "group", ring: nil)
        }
    }

    // Use a private offscreen panel so a recording never includes the desktop.
    private func render(_ model: HubModel, at date: Date, dark: Bool, state: String, ring: ClockRing?) throws {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 950, width: (display.width - 185) / 2, height: 32)
        let right = left.offsetBy(dx: left.width + 185, dy: 0)
        let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
        let content = NotchButton.Content()
        content.placement = placement
        content.summary = Summary(model)
        content.snapshot = NotchPeek(model: model)
        content.displayDate = date
        content.isOpen = ring == nil
        var details = 0, stops = 0
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: { details += 1 }, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.setFrame(placement.windowFrame, display: false)
        host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
        panel.contentView = host
        defer { panel.contentView = nil }
        host.onStopRing = { stops += 1 }
        host.synchronize(event: ring.map(NotchEvent.init(ring:)))
        host.layoutSubtreeIfNeeded()
        let shape = try #require(host.presentedPath)
        let rect = shape.boundingBoxOfPath
        if ring != nil {
            #expect(rect.width == 297 && rect.height == 84)
            let point = CGPoint(x: placement.frame.maxX + 10, y: placement.frame.minY - 24)
            #expect(host.overPill(point))
            let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: panel.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            host.mouseDown(with: click)
            #expect(stops == 1 && details == 0)
        } else {
            #expect(rect.width == 470 && rect.height == 150)
        }

        guard let path = ProcessInfo.processInfo.environment["ARRIVE_CLOCK_SHOTS"] else { return }
        try #require(path.hasPrefix("/"))
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scale: CGFloat = 2
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(scale * host.bounds.width), pixelsHigh: Int(scale * host.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: image)
        let crop = CGRect(x: (rect.minX - 8) * scale, y: 0, width: (rect.width + 16) * scale, height: (rect.height + 8) * scale)
        let cg = try #require(image.cgImage?.cropping(to: crop))
        let png = try #require(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        let name = "clock-\(state)-\(dark ? "dark" : "light").png"
        try png.write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
    }
}
