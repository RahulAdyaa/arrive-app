import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

/// The open notch with made-up data, drawn by the app's own views. Never the screen.
@MainActor
struct NotchPictureTests {
    private nonisolated static let folder = ProcessInfo.processInfo.environment["ARRIVE_NOTCH_PICTURES"]

    @Test(.enabled(if: folder != nil), arguments: ["agents-steps", "agent-unfinished-command", "downloads", "jobs-clickable", "jobs-under-the-pointer", "sound-call", "song", "step-left"])
    func pictures(name: String) throws {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: try #require(Self.folder), isDirectory: true)
        let place = try #require(NSScreen.screens.lazy.compactMap { NotchPlacement(screen: $0) }.first)
        let suite = "NotchPictures-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude", "codex"], forKey: "agentProviders")
        let now = Date()
        var time = now
        let tracker = AgentTracker(automatic: false, now: { time }, list: { _, reply in reply(nil) })
        let model = HubModel(defaults: defaults, agentTracker: tracker)
        defer { model.stop() }
        model.declinePlayback()
        func job(_ source: String, _ title: String, _ seconds: Double, progress: Double? = nil, state: ActivityState = .running,
                 app: String? = nil, download: DownloadInfo? = nil, run: ActionsRun? = nil) throws {
            let job = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1, title: title, state: state, progress: progress,
                               startedAt: now - seconds, updatedAt: now, download: download, run: run)
            if let app { model.setOrigin(job.key, SourceApp(pid: 1, name: app)) }
            try model.accept(job)
        }
        func agent(_ provider: AgentProvider, _ session: String, _ project: String, steps: AgentSteps? = nil) {
            model.agents.receive(.init(provider: provider, session: session, event: "UserPromptSubmit",
                                       application: "com.made-up.app", project: project, applicationPID: 42))
            if let steps {
                model.agents.receive(.init(provider: provider, session: session, event: "PostToolUse",
                                           application: "com.made-up.app", project: project, applicationPID: 42, steps: steps))
            }
        }
        switch name {
        case "agents-steps":
            agent(.claude, "a", "weather-app", steps: AgentSteps(done: 3, total: 7))
            agent(.codex, "b", "recipe-site", steps: AgentSteps(done: 5, total: 6))
        case "agent-unfinished-command":
            agent(.claude, "a", "weather-app")
            model.agents.receive(.init(provider: .claude, session: "a", event: "PreToolUse", application: "com.made-up.app", project: "weather-app",
                                       tool: "Bash", request: "r", applicationPID: 42, command: "npm install"))
            time = now + 75
            tracker.tick()
            #expect(model.agents.rows.first?.detail == "Command not finished: npm install")
        case "downloads":
            try job(DownloadInfo.source, "holiday-photos.zip", 42, progress: 0.47, app: "Google Chrome",
                    download: DownloadInfo(isLarge: true, total: 256_000_000, received: 120_000_000))
            try job(DownloadInfo.source, "podcast.mp3", 12, app: "Google Chrome", download: DownloadInfo(isLarge: true, received: 18_000_000))
        case "jobs-clickable", "jobs-under-the-pointer":
            try job("cli", "npm run build", 74, app: "Terminal")
            try job(ActionsRun.source, "weather-app · Tests", 190, run: ActionsRun(repository: "made-up/weather-app", id: 7))
        case "sound-call": model.setSound(SoundApp(key: "net.whatsapp.WhatsApp", name: "WhatsApp", path: "/made-up", pid: 5))
        case "song": model.setSong(MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window", isPlaying: true, canControl: true))
        default:
            model.agents.codex = CodexTrust(stamp: { "1" }, ask: { false })
            model.agents.codexAsked = true
            agent(.claude, "a", "weather-app", steps: AgentSteps(done: 3, total: 7))
        }
        let content = NotchButton.Content()
        content.placement = place
        content.summary = Summary(model)
        let peek = NotchPeek(model: model)
        content.snapshot = peek
        content.displayDate = name == "agent-unfinished-command" ? now + 75 : now + 64
        content.isOpen = true
        if name == "jobs-clickable" { #expect(peek.rows.map(\.opens).contains("Open Terminal") && peek.rows.map(\.opens).contains("Open the run on GitHub")) }
        if name == "sound-call" { #expect(peek.playerOpens == "Open WhatsApp") }
        if name == "step-left" { #expect(peek.connect == "Codex: one step left") }
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.setFrame(place.windowFrame, display: false)
        host.frame = CGRect(origin: .zero, size: place.windowFrame.size)
        panel.contentView = host
        defer { panel.contentView = nil }
        host.synchronize()
        host.layoutSubtreeIfNeeded()
        if name == "jobs-under-the-pointer" {
            let watch = try #require(PointerTests.watches(host).first)
            watch.change(true)
            RunLoop.main.run(until: .now + 0.4)
            host.layoutSubtreeIfNeeded()
        }
        let size = host.bounds.size, path = try #require(host.presentedPath)
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = size
        host.cacheDisplay(in: host.bounds, to: image)
        let context = try #require(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        context.setFillColor(CGColor(gray: 0.93, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.saveGState()
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.addPath(path)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath()
        context.restoreGState()
        context.draw(try #require(image.cgImage), in: CGRect(origin: .zero, size: size))
        let png = NSBitmapImageRep(cgImage: try #require(context.makeImage())).representation(using: .png, properties: [:])
        try #require(png).write(to: folder.appendingPathComponent(name + ".png"))
    }
}

@MainActor
struct PointerTests {
    static func watches(_ view: NSView) -> [PointerWatch.Watch] {
        (view as? PointerWatch.Watch).map { [$0] } ?? view.subviews.flatMap(watches)
    }

    /// The notch is never the active window, so SwiftUI's own hover stays silent.
    @Test func aRowThatOpensSomethingLightsUpAndNeverTakesTheClick() throws {
        _ = NSApplication.shared
        var panels: [NSPanel] = []
        defer { panels.forEach { $0.orderOut(nil); $0.contentView = nil } }
        func host(_ link: SourceLink?) -> NSHostingView<AnyView> {
            let host = NSHostingView(rootView: AnyView(Color.black.frame(width: 80, height: 30).opens(link, reach: CGSize(width: 6, height: 6)).padding(20)))
            host.frame = CGRect(x: 0, y: 0, width: 120, height: 70)
            let panel = FloatingPanel(shadow: false)
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.setFrame(host.frame, display: false)
            panel.contentView = host
            panels.append(panel)
            // As the real notch is. macOS 15 doesn't move an animation on in a
            // window that was never on screen.
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            return host
        }
        func until(_ done: () throws -> Bool) rethrows -> Bool {
            let end = Date.now + 5
            while Date.now < end { if try done() { return true }; RunLoop.main.run(until: .now + 0.05) }
            return try done()
        }
        func edge(_ host: NSView) throws -> CGFloat {
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            return try #require(image.colorAt(x: Int(17 * scale), y: Int(35 * scale))).alphaComponent
        }
        #expect(Self.watches(host(nil)).isEmpty)
        let link = host(SourceLink(label: "Open Terminal") {})
        let watch = try #require(Self.watches(link).first)
        #expect(watch.hitTest(CGPoint(x: 1, y: 1)) == nil)
        #expect(watch.trackingAreas.contains { $0.options.isSuperset(of: [.activeAlways, .mouseEnteredAndExited]) })
        let before = try edge(link)
        watch.change(true)
        #expect(try until { try edge(link) > before + 0.05 })
        watch.change(false)
        #expect(try until { abs(try edge(link) - before) < 0.02 })
    }
}
