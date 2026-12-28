import AppKit
import HubCore
import Testing
@testable import Arrive

/// Rasterize the test panel alone. ARRIVE_TEST_Q1 optionally saves its four
/// crops for review without screen recording or access to the user's desktop.
@MainActor
struct NotchEventRenderTests {
    @Test func eventSurfaceAndPills() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let suite = "Surface-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { false }, trackMouse: false, look: { nil })
        // Keep the fixture independent of the frontmost app's Space.
        var hidden = false
        presenter.menuHidden = { _ in hidden }
        defer {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        let now = Date()
        let job = Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                           title: "make", state: .failed, startedAt: now.addingTimeInterval(-68), updatedAt: now)
        try model.accept(job)
        presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
        let panel = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(panel.contentView as? NotchHostingView)
        let placement = try #require(host.rootView.content.placement)
        let failed = NotchEvent(kind: .failed, title: job.title, subtitle: "Failed after 1m 8s",
                                key: job.key, hasLog: true)
        let done = NotchEvent(kind: .done, title: "npm test", subtitle: "Finished in 4m 12s")
        let events: [(String, NotchEvent)] = [
            ("running", .init(kind: .running, title: "Download", subtitle: "About 1 min left", progress: 0.62)),
            ("job-done", done), ("job-failed", failed),
            ("group-1-of-2", .init(kind: .group, title: "Wait for all",
                                   subtitle: "npm test ready · make running", segments: [true, false]))
        ]
        for (name, event) in events {
            host.synchronize(event: event)
            try await Task.sleep(for: .milliseconds(120))
            try inspect(host, placement: placement, name: name)
        }
        host.synchronize()

        // Exercise the native click path after dwelling longer than hover
        // intent. The log pill, its surrounding row and Show route separately.
        var logs: [ActivityKey] = [], details = 0
        presenter.onViewLog = { key, _, _ in logs.append(key) }
        presenter.onClick = { _, _ in details += 1 }
        for (item, pill) in [(failed, true), (failed, false), (done, true)] {
            presenter.enqueue(item)
            try await Task.sleep(for: .milliseconds(850))
            try #require(presenter.currentEvent == item)
            let camera = placement.frame
            let point = CGPoint(x: pill ? camera.maxX + 10 : camera.midX, y: camera.minY - 24)
            #expect(host.overPill(point) == pill)
            host.onPointer?(point)
            if pill { try await Task.sleep(for: .milliseconds(180)) }
            #expect(presenter.currentEvent == item && !panel.ignoresMouseEvents)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                panel.sendEvent(event)
            }
            #expect(presenter.currentEvent == nil)
            #expect(logs == [job.key])
        }
        #expect(details == 2)

        #if DEBUG
        // If the menu disappears during warmup, recheck before revealing
        // the routine message and release the high-rate display request.
        presenter.enqueue(done)
        #expect(presenter.requestingHighRate)
        hidden = true
        try await Task.sleep(for: .milliseconds(200))
        #expect(presenter.currentEvent == nil && !presenter.requestingHighRate)
        presenter.enqueue(done)
        #expect(!presenter.requestingHighRate)
        #endif
    }

    private func inspect(_ host: NotchHostingView, placement: NotchPlacement, name: String) throws {
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        let camera = placement.frame.offsetBy(dx: -placement.windowFrame.minX, dy: -placement.frame.minY)
        let shape = placement.path(at: .zero, stretch: 1)
        let rect = shape.boundingBoxOfPath
        let bytes = try #require(image.bitmapData)
        try #require(image.bitsPerSample == 8 && image.samplesPerPixel == 4 && image.hasAlpha)
        let alpha = image.bitmapFormat.contains(.alphaFirst) ? 0 : 3
        // Count pixels whose cells miss the outline, allowing the antialiased edge.
        let edge = shape.copy(strokingWithWidth: 2 / scale, lineCap: .round, lineJoin: .round, miterLimit: 1)
        var left = image.pixelsWide, right = 0, outside = 0, mark = 0, status = 0, below = 0
        for y in 0..<image.pixelsHigh {
            let row = bytes.advanced(by: y * image.bytesPerRow)
            for x in 0..<image.pixelsWide where row[4 * x + alpha] != 0 {
                let point = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                if !shape.contains(point) && !edge.contains(point) { outside += 1 }
                left = min(left, x)
                right = max(right, x + 1)
                let rgb = row.advanced(by: 4 * x + (alpha == 0 ? 1 : 0))
                if max(rgb[0], rgb[1], rgb[2]) > 60 {
                    if point.y >= camera.maxY { below += 1 }
                    else if point.x < camera.minX { mark += 1 }
                    else if point.x > camera.maxX { status += 1 }
                }
            }
        }
        let l = camera.minX - CGFloat(left) / scale, r = CGFloat(right) / scale - camera.maxX
        print("Q1 \(name): \(scale)x, wings \(l) / \(r) pt, outside \(outside), ink \(mark) / \(status) / \(below)")
        #expect(abs(l - 56) <= 1 && abs(r - 56) <= 1 && abs(r - l) <= 1)
        #expect(outside == 0)
        #expect(mark > 0 && status > 0 && below > 0)
        if let dir = ProcessInfo.processInfo.environment["ARRIVE_TEST_Q1"] {
            let folder = URL(fileURLWithPath: dir)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let crop = CGRect(x: (rect.minX - 8) * scale, y: 0, width: (rect.width + 16) * scale,
                              height: (rect.height + 6) * scale)
            let cg = try #require(image.cgImage?.cropping(to: crop))
            let png = try #require(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent(name + ".png"))
        }
    }
}
