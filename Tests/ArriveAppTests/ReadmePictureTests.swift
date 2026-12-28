#if DEBUG
import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class ReadmePlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var picture: NowPlayingPicture?
    func start() {}
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {}
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) { if let picture { reply(picture) } }
}

/// The README's pictures: the app's own views with made-up content, solid,
/// dark and transparent around the shape. Nothing on screen is captured.
/// Set ARRIVE_README_PICTURES to a folder to draw them.
@MainActor struct ReadmePictureTests {
    private nonisolated static let folder = ProcessInfo.processInfo.environment["ARRIVE_README_PICTURES"]
    private let scale: CGFloat = 3
    private let now = Date()

    private func placement() throws -> NotchPlacement {
        try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                    left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                    right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    private func model(_ keys: [String] = [], agents: [AgentProvider] = [], player: ReadmePlayer? = nil, output: String? = nil,
                       _ body: (HubModel) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = "ArriveReadme-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["hasLaunched"] + keys { defaults.set(true, forKey: key) }
        defaults.set(agents.map(\.rawValue), forKey: "agentProviders")
        defaults.set(agents.contains(.claude) ? ["claude"] : [], forKey: "agentAnswerProviders")
        let sound = output.map { name in SoundOutput(read: { SoundOutput.label(name: name, transport: nil, port: nil) }, watch: { _ in {} }) }
        let model = player.map { HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: PermissionInput()), nowPlaying: $0,
                                          soundOutput: sound, songGap: .zero) } ?? HubModel(defaults: defaults)
        model.agents.chime = {}
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        try await body(model)
    }

    private func beat(_ view: NSView) {
        (view as? WaveBars)?.levels([0.35, 0.68, 1, 0.55, 0.28])
        view.subviews.forEach(beat)
    }

    /// Fills `shape` in black, draws `view` on it and crops to its box.
    private func save(_ view: NSView, _ name: String, at origin: CGPoint = .zero, in size: CGSize? = nil, on shape: CGPath? = nil) throws {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds, whole = size ?? bounds.size
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = bounds.size
        view.cacheDisplay(in: bounds, to: image)
        let context = try #require(CGContext(data: nil, width: Int(whole.width * scale), height: Int(whole.height * scale),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        if let shape {
            context.saveGState()
            context.translateBy(x: 0, y: whole.height)
            context.scaleBy(x: 1, y: -1)
            context.addPath(shape)
            context.fillPath()
            context.restoreGState()
        }
        context.draw(try #require(image.cgImage), in: CGRect(x: origin.x, y: whole.height - origin.y - bounds.height, width: bounds.width, height: bounds.height))
        var result = try #require(context.makeImage())
        if let box = shape?.boundingBoxOfPath {
            let cut = CGRect(x: box.minX * scale, y: box.minY * scale, width: box.width * scale, height: box.height * scale).integral
            result = try #require(result.cropping(to: cut))
        }
        let png = NSBitmapImageRep(cgImage: result)
        png.size = CGSize(width: CGFloat(result.width) / scale, height: CGFloat(result.height) / scale)
        try #require(png.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: Self.folder!).appendingPathComponent(name + ".png"))
        print("README \(name): \(png.size.width) x \(png.size.height) pt")
    }

    private func notch(_ model: HubModel, _ name: String, event: NotchEvent? = nil, closed: Bool = false) throws {
        let placement = try placement(), content = NotchButton.Content()
        content.placement = placement
        content.summary = Summary(model)
        content.snapshot = NotchPeek(model: model)
        content.displayDate = now
        content.isOpen = event == nil && !closed
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.setFrame(placement.windowFrame, display: false)
        host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
        panel.contentView = host
        defer { panel.contentView = nil }
        host.synchronize(event: event)
        if closed { host.showAttention(!model.agents.waiting.isEmpty) }
        host.layoutSubtreeIfNeeded()
        beat(host)
        try save(host, name, on: host.presentedPath)
    }

    private func details(_ model: HubModel, _ name: String, dark: Bool = true) throws {
        let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {}, solid: true,
                                                         snapshotDate: .now).environment(\.colorScheme, dark ? .dark : .light))
        let panel = FloatingPanel(shadow: false)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.contentView = host
        defer { panel.contentView = nil }
        // A card measures itself first, then the panel grows.
        for _ in 0..<4 {
            panel.setContentSize(host.fittingSize)
            RunLoop.main.run(until: .now + 0.05)
        }
        try save(host, name)
    }

    private func session(_ model: HubModel, _ provider: AgentProvider, _ project: String, _ title: String, _ event: String, _ seconds: Double) {
        func send(_ event: String, _ time: Date, _ tool: String? = nil, _ request: String? = nil) {
            model.agents.receive(AgentPacket(provider: provider, session: provider.rawValue, event: event, at: time, owner: getpid(),
                application: "com.apple.Terminal", project: project, title: title, tool: tool, request: request, turn: "t"))
        }
        send("UserPromptSubmit", now.addingTimeInterval(-seconds))
        send(event, now.addingTimeInterval(-12), event == "Stop" ? nil : "Bash", event == "Stop" ? nil : "call_1")
    }

    @Test(.enabled(if: folder != nil)) func agents() async throws {
        try await model(agents: [.claude, .codex]) { model in
            session(model, .claude, "weather-app", "Fix the login test", "PermissionRequest", 72)
            session(model, .codex, "arrive-web", "Write the launch notes", "PreToolUse", 194)
            model.agents.asked(AgentAsk(provider: .claude, session: "claude", tool: "Bash", fields: [
                .init(name: "command", value: "npm test -- login"), .init(name: "in folder", value: "~/Code/weather-app")]))
            #expect(model.agents.answers.pending.count == 1)
            try details(model, "allow-deny")
        }
        try await model(agents: [.claude, .codex, .zcode]) { model in
            session(model, .claude, "weather-app", "Fix the login test", "PermissionRequest", 72)
            session(model, .codex, "arrive-web", "Write the launch notes", "PreToolUse", 194)
            session(model, .zcode, "weather-app", "Rename the settings page", "Stop", 260)
            try await Task.sleep(for: .seconds(1))
            try notch(model, "agents")
        }
    }

    private func task(_ model: HubModel, _ provider: AgentProvider, _ title: String, _ event: String, ago: Double, since: Double = 95,
                      tool: String? = "Bash", reason: String? = nil) {
        for (event, time) in [("UserPromptSubmit", since), (event, ago)] {
            let isPrompt = event == "UserPromptSubmit"
            model.agents.receive(AgentPacket(provider: provider, session: provider.rawValue, event: event, at: .now - time, owner: getpid(),
                application: "com.apple.Terminal", project: "weather-app", title: title, tool: isPrompt ? nil : tool,
                reason: isPrompt ? nil : reason))
        }
    }

    private func everyState(_ model: HubModel) {
        model.agents.isFrontmost = { _ in false }
        task(model, .kimi, "Fix the login test", "PermissionRequest", ago: 24)
        task(model, .qwen, "Plan the settings page", "PreToolUse", ago: 12, tool: "AskUserQuestion")
        task(model, .antigravity, "Find the slow query", "PreToolUse", ago: 5)
        task(model, .gemini, "Translate the guide", "PreToolUse", ago: 400, since: 640)
        task(model, .cursor, "Tidy up the tests", "Stop", ago: 15, tool: nil)
    }

    /// One picture of many agents, dark above and light below.
    @Test(.enabled(if: folder != nil)) func everyAgent() async throws {
        let all = AgentProvider.allCases
        try await model(agents: all) { model in
            everyState(model)
            try await Task.sleep(for: .seconds(1))
            #expect(Set(model.agents.rows.map(\.state)) == [.waiting, .working, .quiet, .finished])
            try notch(model, "q28-closed", closed: true)
            try notch(model, "q28-alert", event: NotchEvent(waiting: model.agents.waiting.filter { $0.provider == .kimi }))
            try notch(model, "q28-hover")
        }
        for dark in [true, false] {
            let mode = dark ? "dark" : "light"
            try await model(agents: all) { model in
                everyState(model)
                task(model, .copilot, "Rename the weather icons", "Notification", ago: 430, since: 500, tool: nil, reason: "permission_prompt")
                try await Task.sleep(for: .seconds(1))
                try details(model, "q28-panel-" + mode, dark: dark)
            }
            try await model { model in
                let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/ArriveReadme-" + UUID().uuidString))
                defer { try? FileManager.default.removeItem(at: paths.directory) }
                model.paths = paths
                let choices = SetupChoices(found: [.claude, .codex, .antigravity, .gemini, .cursor], first: true)
                let host = NSHostingView(rootView: SetupView(model: model, choices: choices, close: {}).environment(\.colorScheme, dark ? .dark : .light))
                let panel = FloatingPanel(shadow: false)
                panel.activeLook = true
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                panel.contentView = host
                defer { panel.contentView = nil }
                for _ in 0..<3 { panel.setContentSize(host.fittingSize); RunLoop.main.run(until: .now + 0.05) }
                try save(host, "q28-setup-" + mode)
            }
        }
        func part(_ name: String) throws -> CGImage {
            let data = try Data(contentsOf: URL(fileURLWithPath: Self.folder!).appendingPathComponent(name + ".png"))
            return try #require(NSBitmapImageRep(data: data)?.cgImage)
        }
        let gap = 40.0, whole = CGSize(width: 470 + 360 + 400 + gap * 4, height: 700)
        let context = try #require(CGContext(data: nil, width: Int(whole.width * scale), height: Int(whole.height * 2 * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        for (mode, bottom) in [("dark", whole.height), ("light", 0)] {
            context.setFillColor(mode == "dark" ? CGColor(red: 0.17, green: 0.20, blue: 0.27, alpha: 1) : CGColor(red: 0.84, green: 0.88, blue: 0.94, alpha: 1))
            context.fill(CGRect(origin: CGPoint(x: 0, y: bottom), size: whole))
            func column(_ names: [String], center: Double, from start: Double) throws {
                var top = start
                for name in names {
                    let image = try part(name), width = Double(image.width) / scale, tall = Double(image.height) / scale
                    context.draw(image, in: CGRect(x: center - width / 2, y: bottom + whole.height - top - tall, width: width, height: tall))
                    top += tall + gap * 2
                }
                #expect(top - gap <= whole.height)
            }
            try column(["q28-closed", "q28-alert", "q28-hover"], center: gap + 235, from: gap)
            try column(["q28-panel-" + mode], center: gap * 2 + 470 + 180, from: gap)
            try column(["q28-setup-" + mode], center: gap * 3 + 470 + 360 + 200, from: gap)
        }
        let png = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
        try #require(png.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: Self.folder!).appendingPathComponent("q28.png"))
    }

    @Test(.enabled(if: folder != nil)) func files() async throws {
        try await model(["showShelf"]) { model in
            let place = URL(fileURLWithPath: "/private/tmp/ArriveReadme-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: place) }
            let urls = try ["Launch plan.pdf", "Forecast.png", "Release notes.txt"].map { name in
                let url = place.appendingPathComponent(name)
                try Data("x".utf8).write(to: url)
                return url
            }
            model.shelf.add(urls)
            try details(model, "files")
            // The drop area's own shape and label, fully open.
            let area = try placement().dropArea, size = area.windowFrame.size
            let shape = area.path(at: .init(1, NotchPlacement.dropDepth))
            for (name, content) in [("drop", ShelfDropContent(stage: .over)),
                                    ("drop-kept", ShelfDropContent(stage: .kept(3), icons: urls.map { NSWorkspace.shared.icon(forFile: $0.path) }))] {
                let label = NSHostingView(rootView: ShelfDropLabel(content: content))
                label.sizingOptions = []
                let panel = FloatingPanel(shadow: false)
                panel.setContentSize(CGSize(width: area.platformWidth - 24, height: NotchPlacement.dropDepth))
                panel.contentView = label
                defer { panel.contentView = nil }
                RunLoop.main.run(until: .now + 0.1)
                try save(label, name, at: CGPoint(x: (size.width - area.platformWidth) / 2 + 12, y: area.frame.height), in: size, on: shape)
            }
        }
    }

    @Test(.enabled(if: folder != nil)) func music() async throws {
        guard #available(macOS 14.2, *) else { return }
        let player = ReadmePlayer()
        try await model(["showMusic", "showAnySound", "showNowPlaying"], player: player, output: "AirPods Pro") { model in
            let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/ArriveReadme-" + UUID().uuidString))
            defer { try? FileManager.default.removeItem(at: paths.directory) }
            model.paths = paths
            model.setSoundDisplay(available: true)
            let chrome = SoundApp(key: "com.google.Chrome", name: "Google Chrome", path: "/Applications/Google Chrome.app", pid: 42)
            model.setSound(chrome)
            await SoundAppIcon.prepare(chrome)
            let raw: [String: Any] = ["bundleIdentifier": chrome.key, "processIdentifier": 42, "playing": true,
                "title": "Paper Lantern - Night Ferry", "artist": "Harbour Street", "contentItemIdentifier": "one",
                "durationMicros": 199_000_000, "elapsedTimeMicros": 115_200_000,
                "supportedCommands": [0, 1, 4, 5].map { ["id": $0, "enabled": true] as [String: Any] }]
            let item = try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: raw)))
            player.picture = (item, try #require(SongCover(data: MadeUpCover.video)))
            player.onChange?(item)
            for _ in 0..<80 where model.cover == nil { try await Task.sleep(for: .milliseconds(25)) }
            #expect(model.cover != nil)
            try notch(model, "music")
        }
    }

    @Test(.enabled(if: folder != nil)) func done() async throws {
        try await model { model in
            try notch(model, "done", event: NotchEvent(kind: .done, title: "npm test", subtitle: "Finished in 1m 12s"))
        }
    }

    @Test(.enabled(if: folder != nil)) func icon() throws {
        let renderer = ImageRenderer(content: ArriveMark(iconSize: 512).frame(width: 512, height: 512))
        let png = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        try #require(png.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: Self.folder!).appendingPathComponent("icon.png"))
        #expect(png.pixelsWide == 512)
    }
}
#endif
