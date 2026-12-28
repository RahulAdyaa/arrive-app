#if DEBUG
import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

/// Generated covers, made-up songs and the fixture's own views. Never the
/// screen, a real player or its media controls.
@MainActor private final class PreviewPlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var picture: NowPlayingPicture?
    func start() {}
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {}
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) { if let picture { reply(picture) } }
}

@MainActor struct SongCoverPreviewTests {
    private static let folder = ProcessInfo.processInfo.environment["ARRIVE_Q22_RENDERS"]
    private let covers: [(String, SongCover?)] = [
        ("sunset", MadeUpCover.sunset), ("leaf", MadeUpCover.leaf), ("night", MadeUpCover.night),
        ("ring", MadeUpCover.ring), ("mono", MadeUpCover.mono), ("video", MadeUpCover.video), ("none", nil)].map { ($0, $1.flatMap(SongCover.init)) }

    private func placement() throws -> NotchPlacement {
        try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                    left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                    right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    private func save(_ image: CGImage, _ name: String) throws {
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: Self.folder!).appendingPathComponent(name + ".png"))
    }

    private func beat(_ view: NSView) {
        (view as? WaveBars)?.levels([0.35, 0.68, 1, 0.55, 0.28])
        view.subviews.forEach(beat)
    }

    private func capture(_ view: NSView, _ name: String, on shape: CGPath? = nil) throws {
        view.layoutSubtreeIfNeeded()
        if name != "hover-paused" { beat(view) }
        let size = view.bounds.size
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = size
        view.cacheDisplay(in: view.bounds, to: image)
        guard let shape else { return try save(try #require(image.cgImage), name) }
        // A cached display rounds all four corners of the body. The screen
        // only rounds the lower two, so fill the real outline first.
        let context = try #require(CGContext(data: nil, width: image.pixelsWide, height: image.pixelsHigh,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.saveGState()
        context.translateBy(x: 0, y: size.height * 2)
        context.scaleBy(x: 2, y: -2)
        context.addPath(shape)
        context.fillPath()
        context.restoreGState()
        context.draw(try #require(image.cgImage), in: CGRect(x: 0, y: 0, width: image.pixelsWide, height: image.pixelsHigh))
        try save(try #require(context.makeImage()), name)
    }

    @Test(.enabled(if: folder != nil)) func closedNotch() async throws {
        _ = NSApplication.shared
        let wings = WaveWings(orderFront: false)
        defer { wings.hide(animated: false) }
        for (name, cover) in covers {
            wings.setCover(cover)
            for paused in [false, true] {
                wings.show(placement: try placement(), source: .spotify, paused: paused, reduceMotion: false)
                await wings.waitForIcon()
                wings.levels(paused ? nil : [0.35, 0.68, 1, 0.55, 0.28])
                let size = wings.body.bounds.size
                let context = try #require(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2),
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.scaleBy(x: 2, y: 2)
                wings.body.render(in: context)
                try save(try #require(context.makeImage()), "closed-\(name)-\(paused ? "paused" : "playing")")
            }
        }
    }

    @Test(.enabled(if: folder != nil), arguments: [false, true]) func hoverAndPanel(agents: Bool) async throws {
        guard #available(macOS 14.2, *) else { return }
        _ = NSApplication.shared
        let suite = "ArriveSongPreview-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["hasLaunched", "showMusic", "showAnySound", "showNowPlaying"] { defaults.set(true, forKey: key) }
        defaults.set(["codex", "claude"], forKey: "agentProviders")
        let player = PreviewPlayer()
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: PermissionInput()),
                             nowPlaying: player, songGap: .zero)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        let chrome = SoundApp(key: "com.google.Chrome", name: "Google Chrome", path: "/Applications/Google Chrome.app", pid: 42)
        model.setSound(chrome)
        await SoundAppIcon.prepare(chrome)
        let now = Date()

        func play(_ title: String, _ artist: String, _ cover: String, playing: Bool = true, length: Bool = true,
                  commands: [Int] = [0, 1, 4, 5]) async throws {
            let picture = try #require(covers.first { $0.0 == cover }).1
            var raw: [String: Any] = ["bundleIdentifier": chrome.key, "processIdentifier": 42, "playing": playing,
                                      "title": title, "artist": artist, "contentItemIdentifier": title,
                                      "supportedCommands": commands.map { ["id": $0, "enabled": true] as [String: Any] }]
            if length { raw["durationMicros"] = 199_000_000; raw["elapsedTimeMicros"] = 115_200_000 + title.count }
            let item = try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: raw)))
            player.picture = picture.map { (item, $0) }
            player.onChange?(item)
            // The previous cover stays for up to a second.
            for _ in 0..<80 where model.cover != picture { try await Task.sleep(for: .milliseconds(25)) }
            #expect(model.cover == picture && (model.songTime != nil) == length)
        }

        func hover(_ name: String) throws {
            let placement = try placement()
            let content = NotchButton.Content()
            content.placement = placement
            content.summary = Summary(model)
            content.snapshot = NotchPeek(model: model)
            content.displayDate = now
            content.isOpen = true
            let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
            let panel = FloatingPanel(shadow: false)
            panel.setFrame(placement.windowFrame, display: false)
            host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
            panel.contentView = host
            defer { panel.contentView = nil }
            host.synchronize()
            try capture(host, "hover-" + name, on: host.presentedPath)
        }

        func details(_ name: String) throws {
            for dark in [false, true] {
                let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700),
                    close: {}, solid: true, snapshotDate: now).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                #expect(size.width == 360)
                let panel = FloatingPanel(shadow: false)
                panel.appearance = host.appearance
                panel.setContentSize(size)
                panel.contentView = host
                defer { panel.contentView = nil }
                try capture(host, "\(name)-\(dark ? "dark" : "light")")
            }
        }

        func playing() async throws { try await play("Paper Lantern - Night Ferry", "Harbour Street Music", "video") }
        func job(_ title: String, _ seconds: Double, _ progress: Double? = nil) throws {
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1, title: title, state: .running,
                                      progress: progress, startedAt: now.addingTimeInterval(-seconds), updatedAt: now))
        }
        guard agents else {
            try hover("sound")
            try await play("Glass Garden", "Mira Okafor", "sunset", commands: [0, 1])
            try await play("Glass Garden", "Mira Okafor", "sunset", playing: false, commands: [0, 1])
            try hover("paused")
            try await play("Harbour Radio: Eight Hours of Rain and Quiet Piano for Working Late", "", "night", length: false)
            try hover("no-length")
            try await playing()
            try hover("playing")
            try details("panel")
            try job("Build arrive-web", 80)
            try hover("job")
            try job("npm test", 24)
            try hover("wait")
            try job("Export video", 194, 0.62)
            model.visible.forEach { model.toggleJob($0.activity.key) }
            return try hover("jobs")
        }

        try await playing()
        let hub = model.agents
        hub.chime = {}
        @MainActor func session(_ provider: AgentProvider, _ id: String, _ project: String, _ title: String, _ seconds: Double) {
            let time = now.addingTimeInterval(-seconds)
            hub.receive(.init(provider: provider, session: id, event: "UserPromptSubmit", at: time, owner: getpid(),
                              application: "com.apple.Terminal", project: project, title: title))
            hub.receive(.init(provider: provider, session: id, event: "PreToolUse", at: time, owner: getpid(), tool: "Read"))
        }
        session(.claude, "one", "Arrive", "Fix the sidebar width", 252)
        try hover("agent")
        session(.codex, "two", "acme", "Fix the empty report crash", 74)
        session(.claude, "three", "arrive-web", "Write the launch notes", 31)
        try details("panel-agents")
        try job("Build arrive-web", 80)
        try hover("agents")
        hub.usage.setWorking(false)
        hub.usage.configure([.codex, .claude])
        for (provider, used) in [(AgentProvider.codex, 62.0), (.claude, 35)] {
            hub.usage.receive(provider, UsageSnapshot(fiveHour: UsageWindow(usedPercent: used, resetsAt: now + 4300),
                                                      weekly: UsageWindow(usedPercent: used + 9, resetsAt: now + 86000)))
        }
        try hover("usage")
    }
}
#endif
