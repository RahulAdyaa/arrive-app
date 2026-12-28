import AppKit
import ArriveIPC
import Darwin
import HubCore
import Testing
@testable import Arrive

@MainActor
struct PeekActionTests {
    /// Use a private panel and local AppKit events. No system cursor movement,
    /// focus changes or interaction with the user's running Arrive instance.
    @Test func hoverRoutesLogPillSeparatelyFromRowAndShow() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let suite = "PeekAction-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, clock: { 0 })
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        model.paths = paths
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { false }, speed: 3, trackMouse: false)
        defer {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: paths.directory)
        }

        let now = Date()
        let job = Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                           title: "make", state: .failed, startedAt: now.addingTimeInterval(-68), updatedAt: now)
        let file = paths.directory.appendingPathComponent("stderr-\(job.id).txt")
        func capture(_ value: String) throws {
            try Data(value.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        try capture("Before hover")
        // Use an old access time while keeping the capture fresh. Metadata
        // probes (open + fstat) leave it alone on filesystems tracking reads.
        let dates = [timeval(tv_sec: 1, tv_usec: 0), timeval(tv_sec: time(nil), tv_usec: 0)]
        let changed = dates.withUnsafeBufferPointer { utimes(file.path, $0.baseAddress) }
        try #require(changed == 0)

        var details = 0, logKeys: [ActivityKey] = []
        var clickedText: String?
        presenter.onClick = { _, _ in details += 1 }
        presenter.onViewLog = { key, _, _ in
            logKeys.append(key)
            clickedText = CapturedLog(key: key, model: model)?.text
        }
        try model.accept(job)
        presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
        let panel = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(panel.contentView as? NotchHostingView)
        let content = host.rootView.content
        let placement = try #require(content.placement)
        let camera = placement.frame
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1))
        }
        func hover(trailing: Bool, hasLog: Bool) async throws -> CGPoint {
            let actions = details + logKeys.count
            presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
            host.mouseMoved(with: try event(.mouseMoved, CGPoint(x: camera.midX, y: camera.midY)))
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !content.settled && .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(content.settled)
            let peek = try #require(content.peek)
            #expect(peek.rows.count == 1 && peek.logKeys.contains(job.key) == hasLog)
            let cardX = camera.midX - placement.platformWidth / 2 + 24
            let cardWidth = floor((placement.platformWidth - 48 - 7) * 0.57)
            let point = CGPoint(x: cardX + (trailing ? cardWidth - 12 - 31 : 46),
                                y: camera.minY - NotchPeek.top - peek.cardHeight / 2)
            host.mouseMoved(with: try event(.mouseMoved, point))
            #expect(!panel.isKeyWindow && !panel.ignoresMouseEvents)
            #expect(details + logKeys.count == actions)
            return point
        }
        func click(_ point: CGPoint) async throws {
            panel.sendEvent(try event(.leftMouseDown, point))
            panel.sendEvent(try event(.leftMouseUp, point))
            await Task.yield()
            #expect(content.peek == nil && panel.ignoresMouseEvents)
        }

        try await click(hover(trailing: false, hasLog: true))
        #expect(details == 1 && logKeys.isEmpty)
        let pill = try await hover(trailing: true, hasLog: true)
        var info = stat()
        let result = lstat(file.path, &info)
        try #require(result == 0)
        #expect(info.st_atimespec.tv_sec == 1)
        // Even if the filesystem disables access timestamps, replacement
        // verifies that the log is resolved from the live key on click.
        try capture("At click")
        try await click(pill)
        #expect(details == 1 && logKeys == [job.key])
        #expect(clickedText == "At click")

        try FileManager.default.removeItem(at: file)
        try await click(hover(trailing: true, hasLog: false))
        #expect(details == 2 && logKeys == [job.key])
        model.dismiss([job.key])
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                  title: "npm test", state: .succeeded,
                                  startedAt: now.addingTimeInterval(-25), updatedAt: now))
        try await click(hover(trailing: true, hasLog: false))
        #expect(details == 3 && logKeys == [job.key])
    }
}
