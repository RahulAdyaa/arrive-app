import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

/// Real pictures of the open views on made-up backgrounds. A process may
/// picture its own windows without any permission. Nothing else is captured.
@MainActor private final class Behind: NSView {
    enum Kind: String, CaseIterable { case white, colour, dark }
    var kind = Kind.white { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        switch kind {
        case .white: NSColor.white.setFill(); bounds.fill()
        case .dark: NSColor.black.setFill(); bounds.fill()
        case .colour:
            NSGradient(colors: [.systemTeal, .systemOrange, .systemPink, .systemIndigo])!.draw(in: bounds, angle: 20)
            NSColor.systemYellow.setFill(); NSBezierPath(ovalIn: NSRect(x: 90, y: bounds.height - 190, width: 150, height: 150)).fill()
            NSColor.systemBlue.setFill(); NSRect(x: 380, y: 0, width: 60, height: bounds.height).fill()
        }
    }
}

@MainActor private struct Studio {
    private typealias Capture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
    let folder: String
    let backdrop = FloatingPanel(shadow: false)
    let behind = Behind()
    private let capture: Capture

    init(folder: String) throws {
        self.folder = folder
        capture = unsafeBitCast(try #require(dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray")), to: Capture.self)
        let screen = try #require(NSScreen.main).frame
        backdrop.contentView = behind
        backdrop.ignoresMouseEvents = true
        backdrop.setFrame(CGRect(x: screen.midX - 320, y: screen.maxY - 660, width: 640, height: 560), display: true)
        backdrop.orderFrontRegardless()
    }

    func place(_ panel: NSPanel) {
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: backdrop.level.rawValue + 1)
        panel.setFrameOrigin(CGPoint(x: backdrop.frame.midX - panel.frame.width / 2, y: backdrop.frame.maxY - panel.frame.height))
        panel.orderFrontRegardless()
    }

    func picture(_ panel: NSPanel) throws -> CGImage {
        let ids = [panel, backdrop].map { UnsafeRawPointer(bitPattern: UInt($0.windowNumber)) }
        let list = ids.withUnsafeBufferPointer { CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress!), $0.count, nil)! }
        return try #require(capture(backdrop.frame.flippedToDisplay, list, 1 << 3)?.takeRetainedValue())
    }

    func save(_ image: CGImage, _ name: String) throws {
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    func overEach(_ panel: NSPanel, _ name: String) async throws {
        for kind in Behind.Kind.allCases {
            behind.kind = kind
            try await Task.sleep(for: .milliseconds(250))
            try save(try picture(panel), "\(name)-\(kind.rawValue)")
        }
    }
}

private extension CGRect {
    @MainActor var flippedToDisplay: CGRect {
        CGRect(x: minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - maxY, width: width, height: height)
    }
}

@MainActor private final class PicturePlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var picture: NowPlayingPicture?
    func start() {}
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {}
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) { if let picture { reply(picture) } }
}

@MainActor struct GlassPictureTests {
    private nonisolated static let folder = ProcessInfo.processInfo.environment["ARRIVE_Q24_PICTURES"]

    private func beat(_ view: NSView) {
        (view as? WaveBars)?.levels([0.35, 0.68, 1, 0.55, 0.28])
        view.subviews.forEach(beat)
    }

    private nonisolated static let requests = ProcessInfo.processInfo.environment["ARRIVE_ANSWER_PICTURES"]

    @Test(.enabled(if: requests != nil)) func requestCards() async throws {
        _ = NSApplication.shared
        let studio = try Studio(folder: Self.requests!), sample = try RequestPanel()
        defer { studio.backdrop.orderOut(nil); sample.close() }
        studio.behind.kind = .colour
        for name in RequestPanel.requests.keys.sorted() {
            sample.show(name)
            for dark in [true, false] {
                let panel = FloatingPanel(shadow: true)
                panel.activeLook = true
                sample.settle(NSHostingView(rootView: sample.panel(solid: false)), panel, dark: dark)
                defer { panel.orderOut(nil); panel.contentView = nil }
                studio.place(panel)
                panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: panel.frame.minY - 20))
                try await Task.sleep(for: .milliseconds(200))
                try studio.save(try studio.picture(panel), "\(name)-\(dark ? "dark" : "light")")
            }
        }
    }

    private nonisolated static let downloads = ProcessInfo.processInfo.environment["ARRIVE_DOWNLOAD_PICTURES"]

    @Test(.enabled(if: downloads != nil)) func downloadRows() async throws {
        _ = NSApplication.shared
        let suite = "ArriveDownloads-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "hasLaunched")
        var now = Date().addingTimeInterval(-14)
        let place = URL(fileURLWithPath: "/private/tmp/made-up-downloads")
        let watch = BrowserDownloads(folder: place, now: { now }, size: { _ in 900 })
        let model = HubModel(defaults: defaults, browserDownloads: watch)
        let studio = try Studio(folder: Self.downloads!)
        defer { studio.backdrop.orderOut(nil); model.stop(); defaults.removePersistentDomain(forName: suite) }
        studio.behind.kind = .colour
        func add(_ name: String, _ done: Int64, of total: Int64?, eta: TimeInterval? = nil, speed: Int? = nil) -> BrowserDownloads.Report {
            let sample = BrowserDownloads.Sample(file: place.appendingPathComponent(name), done: done, total: total,
                                                 eta: eta, speed: speed, downloading: true)
            let report = BrowserDownloads.Report { sample }
            watch.add(report)
            return report
        }
        let kept = [add("Holiday video.mov.crdownload", 420_000_000, of: 1_000_000_000, eta: 95, speed: 6_100_000),
                    add("export.csv.crdownload", 3_000_000, of: nil, speed: 800_000)]
        let done = add("Train tickets.pdf", 900, of: 900), stopped = add("Old backup.zip.crdownload", 200, of: 1000)
        now += 10; watch.tick()
        watch.end(done); watch.end(stopped)
        watch.finished(place.appendingPathComponent("Train tickets.pdf"))
        now += 4; watch.tick()
        #expect(kept.count == 2 && model.visible.count == 4)
        for names in [true, false] {
            if model.showDownloadFileNames != names { model.toggleDownloadFileNames() }
            for dark in [true, false] {
                let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {},
                    glass: GlassLook(tint: GlassLook.tint), snapshotDate: .now))
                let panel = FloatingPanel(shadow: true)
                panel.activeLook = true
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                panel.contentView = host
                panel.setContentSize(host.fittingSize)
                defer { panel.orderOut(nil); panel.contentView = nil }
                studio.place(panel)
                panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: panel.frame.minY - 20))
                try await Task.sleep(for: .milliseconds(250))
                try studio.save(try studio.picture(panel), "panel-\(names ? "names" : "plain")-\(dark ? "dark" : "light")")
            }
        }
        model.toggleDownloadFileNames()
        let placement = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
            left: CGRect(x: 0, y: 950, width: 663.5, height: 32), right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        let content = NotchButton.Content()
        content.placement = placement
        content.summary = Summary(model)
        content.snapshot = NotchPeek(model: model)
        content.look = GlassLook(tint: GlassLook.tint)
        content.isOpen = true
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.activeLook = true
        panel.setFrame(placement.windowFrame, display: false)
        panel.contentView = host
        host.synchronize()
        defer { panel.orderOut(nil); panel.contentView = nil }
        studio.place(panel)
        try await Task.sleep(for: .milliseconds(250))
        try studio.save(try studio.picture(panel), "hover")
    }

    private nonisolated static let shelf = ProcessInfo.processInfo.environment["ARRIVE_SHELF_PICTURES"]

    @Test(.enabled(if: shelf != nil)) func shelfViews() async throws {
        _ = NSApplication.shared
        let suite = "ArriveShelf-" + UUID().uuidString, place = URL(fileURLWithPath: "/private/tmp/" + suite)
        let defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["hasLaunched", "showShelf"] { defaults.set(true, forKey: key) }
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let urls = try ["Quarterly report with a rather long file name.pdf", "Photo.png", "notes.txt", "Old plan.key"].map { name in
            let url = place.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            return url
        }
        let model = HubModel(defaults: defaults)
        let studio = try Studio(folder: Self.shelf!)
        defer {
            studio.backdrop.orderOut(nil); model.stop()
            defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: place)
        }
        studio.behind.kind = .colour
        model.shelf.add(urls)
        try FileManager.default.removeItem(at: urls[3])
        model.shelf.refresh()
        func save(_ panel: FloatingPanel, _ name: String, below: CGFloat = 0) async throws {
            defer { panel.orderOut(nil); panel.contentView = nil }
            studio.place(panel)
            panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: panel.frame.minY - below))
            try await Task.sleep(for: .milliseconds(250))
            try studio.save(try studio.picture(panel), name)
        }
        for dark in [true, false] {
            let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {},
                glass: GlassLook(tint: GlassLook.tint), snapshotDate: .now))
            let panel = FloatingPanel(shadow: true)
            panel.activeLook = true
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            try await save(panel, "panel-\(dark ? "dark" : "light")", below: 20)
        }
        // The drop area as it opens, takes three files and closes.
        let screen = try #require(NSScreen.screens.first)
        let camera = CGRect(x: screen.frame.midX - 92.5, y: screen.frame.maxY - 32, width: 185, height: 32)
        let area = try #require(NotchPlacement(display: screen.frame, safeTop: 32,
            left: CGRect(x: 0, y: camera.minY, width: camera.minX, height: 32),
            right: CGRect(x: camera.maxX, y: camera.minY, width: screen.frame.maxX - camera.maxX, height: 32))).dropArea
        for look in [GlassLook(tint: GlassLook.tint), nil] {
            let view = ShelfDropView(shelf: model.shelf), panel = FloatingPanel(shadow: false)
            panel.activeLook = true
            panel.contentView = view
            panel.setFrame(area.windowFrame, display: false)
            studio.place(panel)
            let kind = look == nil ? "solid" : "glass"
            func picture(_ name: String, after ms: Int) async throws {
                try await Task.sleep(for: .milliseconds(ms))
                try studio.save(try studio.picture(panel), "drop-\(kind)-\(name)")
            }
            view.open(area, look: look, reduceMotion: false)
            try await picture("1-opening", after: 110)
            try await picture("2-ready", after: 800)
            view.show(.over)
            try await picture("3-over", after: 700)
            let board = NSPasteboard.withUniqueName()
            board.clearContents()
            board.writeObjects(urls.prefix(3).map { $0 as NSURL })
            #expect(view.take(board))
            board.releaseGlobally()
            try await picture("4-kept", after: 700)
            view.close(animated: true) {}
            try await picture("5-closing", after: 90)
            view.close(animated: false) {}
            panel.orderOut(nil)
            panel.contentView = nil
        }
    }

    private nonisolated static let output = ProcessInfo.processInfo.environment["ARRIVE_OUTPUT_PICTURES"]

    @Test(.enabled(if: output != nil)) func outputNames() async throws {
        _ = NSApplication.shared
        let suite = "ArriveOutput-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["hasLaunched", "showMusic"] { defaults.set(true, forKey: key) }
        var name = "AirPods Pro"
        let model = HubModel(defaults: defaults, soundOutput: SoundOutput(read: { SoundOutput.label(name: name, transport: nil, port: nil) }, watch: { _ in {} }), songGap: .zero)
        let studio = try Studio(folder: Self.output!)
        defer { studio.backdrop.orderOut(nil); model.stop(); defaults.removePersistentDomain(forName: suite) }
        studio.behind.kind = .colour
        let placement = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
            left: CGRect(x: 0, y: 950, width: 663.5, height: 32), right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        for (index, line) in [("North Window", "AirPods Pro"), ("North Window with the Harbour Street Orchestra", "AirPods Pro"),
                              ("North Window", "Someone's Very Long Living Room Speaker")].enumerated() {
            model.setSong(nil)
            name = line.1
            model.setSong(MusicTrack(source: .spotify, title: "Evening Trains", artist: line.0, isPlaying: true, canControl: true))
            let look = GlassLook(tint: GlassLook.tint), content = NotchButton.Content()
            content.placement = placement
            content.summary = Summary(model)
            content.snapshot = NotchPeek(model: model)
            content.look = look
            content.isOpen = true
            let notch = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
            let details = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {},
                                                                glass: look, snapshotDate: .now))
            for (view, kind) in [(notch as NSView, "notch"), (details, "panel")] {
                let panel = FloatingPanel(shadow: kind == "panel")
                panel.activeLook = true
                panel.appearance = NSAppearance(named: .darkAqua)
                if kind == "notch" { panel.setFrame(placement.windowFrame, display: false) } else { panel.setContentSize(details.fittingSize) }
                panel.contentView = view
                defer { panel.orderOut(nil); panel.contentView = nil }
                notch.synchronize()
                studio.place(panel)
                if kind == "panel" { panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: panel.frame.minY - 20)) }
                try await Task.sleep(for: .milliseconds(250))
                try studio.save(try studio.picture(panel), "\(kind)-\(index)")
            }
        }
    }

    private nonisolated static let agents = ProcessInfo.processInfo.environment["ARRIVE_AGENT_PICTURES"]

    @Test(.enabled(if: agents != nil)) func fourAgents() async throws {
        _ = NSApplication.shared
        let suite = "ArriveAgents-" + UUID().uuidString, now = Date()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "hasLaunched")
        defaults.set(AgentProvider.allCases.map(\.rawValue), forKey: "agentProviders")
        let model = HubModel(defaults: defaults)
        model.agents.chime = {}
        let studio = try Studio(folder: Self.agents!)
        defer { studio.backdrop.orderOut(nil); model.stop(); defaults.removePersistentDomain(forName: suite) }
        studio.behind.kind = .colour
        for (provider, title, event) in [(AgentProvider.claude, "Fix the login test", "PreToolUse"), (.codex, "Check the latest build", "PreToolUse"),
                                         (.zcode, "Rename the settings page", "PermissionRequest"), (.opencode, "Write the release notes", "Stop"),
                                         (.antigravity, "Find the slow query", "PreToolUse"), (.qwen, "Translate the guide", "PermissionRequest"),
                                         (.cursor, "Tidy up the tests", "PostToolUse")] {
            model.agents.receive(AgentPacket(provider: provider, session: provider.rawValue, event: "UserPromptSubmit", at: now.addingTimeInterval(-70),
                                             owner: getpid(), application: "com.apple.Terminal", project: "acme", title: title, turn: "t"))
            model.agents.receive(AgentPacket(provider: provider, session: provider.rawValue, event: event, at: now.addingTimeInterval(-1), owner: getpid(),
                                             tool: event == "Stop" ? nil : "Bash", request: event == "Stop" ? nil : "call_1", turn: "t"))
        }
        try await Task.sleep(for: .seconds(1))
        for (dark, setup) in [(true, false), (false, false), (true, true)] {
            let panel = FloatingPanel(shadow: true)
            panel.activeLook = true
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let view = setup ? AnyView(AgentSettings(model: model, found: [.claude, .codex, .zcode, .opencode, .antigravity]).background(Color(nsColor: .windowBackgroundColor)))
                : AnyView(ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {}, glass: GlassLook(tint: GlassLook.tint), snapshotDate: .now))
            let host = NSHostingView(rootView: view)
            panel.contentView = host
            for _ in 0..<3 { panel.setContentSize(host.fittingSize); try await Task.sleep(for: .milliseconds(50)) }
            defer { panel.orderOut(nil); panel.contentView = nil }
            // Without glass, so this one works with a locked screen too.
            let plain = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: plain)
            try studio.save(try #require(plain.cgImage), "plain-" + (setup ? "setup" : dark ? "dark" : "light"))
            studio.place(panel)
            try await Task.sleep(for: .milliseconds(250))
            try studio.save(try studio.picture(panel), setup ? "setup" : dark ? "dark" : "light")
        }
    }

    @Test(.enabled(if: folder != nil)) func openViews() async throws {
        guard #available(macOS 14.2, *) else { return }
        _ = NSApplication.shared
        let suite = "ArriveGlass-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["hasLaunched", "showMusic", "showAnySound", "showNowPlaying"] { defaults.set(true, forKey: key) }
        let player = PicturePlayer()
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: PermissionInput()), nowPlaying: player, songGap: .zero)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        model.paths = paths
        let studio = try Studio(folder: Self.folder!)
        defer {
            studio.backdrop.orderOut(nil)
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.setSoundDisplay(available: true)
        let chrome = SoundApp(key: "com.google.Chrome", name: "Google Chrome", path: "/Applications/Google Chrome.app", pid: 42)
        model.setSound(chrome)
        await SoundAppIcon.prepare(chrome)
        let raw: [String: Any] = ["bundleIdentifier": chrome.key, "processIdentifier": 42, "playing": true,
            "title": "Paper Lantern - Night Ferry", "artist": "Harbour Street Music", "contentItemIdentifier": "one",
            "durationMicros": 199_000_000, "elapsedTimeMicros": 115_200_000,
            "supportedCommands": [0, 1, 4, 5].map { ["id": $0, "enabled": true] as [String: Any] }]
        let item = try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: raw)))
        player.picture = (item, try #require(SongCover(data: MadeUpCover.video)))
        player.onChange?(item)
        for _ in 0..<80 where model.cover == nil { try await Task.sleep(for: .milliseconds(25)) }

        let placement = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
            left: CGRect(x: 0, y: 950, width: 663.5, height: 32), right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        func notch(_ look: GlassLook?, open: Bool) -> (NotchHostingView, FloatingPanel) {
            let content = NotchButton.Content()
            content.placement = placement
            content.summary = Summary(model)
            content.snapshot = NotchPeek(model: model)
            content.look = look
            content.isOpen = open
            let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
            let panel = FloatingPanel(shadow: false)
            panel.activeLook = look != nil
            panel.setFrame(placement.windowFrame, display: false)
            panel.contentView = host
            host.synchronize()
            return (host, panel)
        }
        func hover(_ name: String, _ look: GlassLook? = GlassLook(tint: GlassLook.tint), event: NotchEvent? = nil) async throws {
            let (host, panel) = notch(look, open: event == nil)
            defer { panel.orderOut(nil); panel.contentView = nil }
            studio.place(panel)
            if let event { host.synchronize(event: event) }
            beat(host)
            try await studio.overEach(panel, name)
        }
        func details(_ name: String, opening: Bool = false) async throws {
            for dark in opening ? [true] : [true, false] {
                let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {},
                    glass: GlassLook(tint: GlassLook.tint), snapshotDate: .now)
                    .scaleEffect(opening ? 0.97 : 1, anchor: .top).opacity(opening ? 0.5 : 1))
                let panel = FloatingPanel(shadow: true)
                panel.activeLook = true
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                panel.setContentSize(host.fittingSize)
                panel.contentView = host
                defer { panel.orderOut(nil); panel.contentView = nil }
                studio.place(panel)
                panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: panel.frame.minY - 40))
                beat(host)
                try await studio.overEach(panel, "\(name)-\(dark ? "dark" : "light")")
            }
        }

        // Opening and closing with the real animation, on colour.
        studio.behind.kind = .colour
        let (host, panel) = notch(GlassLook(tint: GlassLook.tint), open: false)
        studio.place(panel)
        try await Task.sleep(for: .milliseconds(300))
        for open in [true, false] {
            host.rootView.content.isOpen = open
            let start = CACurrentMediaTime()
            var frames = [(Double, CGImage)]()
            await withCheckedContinuation { done in
                host.animate(speed: 1) { done.resume() }
                Task {
                    while CACurrentMediaTime() - start < 0.64 {
                        if let image = try? studio.picture(panel) { frames.append((CACurrentMediaTime() - start, image)) }
                        try? await Task.sleep(for: .milliseconds(8))
                    }
                }
            }
            for want in [0.05, 0.1, 0.15, 0.2, 0.3, 0.45, 0.6] {
                if let frame = frames.min(by: { abs($0.0 - want) < abs($1.0 - want) }) {
                    try studio.save(frame.1, String(format: "motion-%@-%03d", open ? "open" : "close", Int(frame.0 * 1000)))
                }
            }
            if open {
                try await Task.sleep(for: .milliseconds(120))
                host.finishReveal()
                try await Task.sleep(for: .milliseconds(200))
                try studio.save(try studio.picture(panel), "motion-open-settled")
            }
        }
        #expect(host.glass == nil)
        panel.orderOut(nil)

        try await hover("hover-song")
        try await hover("hover-song-solid", nil)
        try await details("panel-song")
        try await hover("event", event: NotchEvent(kind: .done, title: "Paper boats.zip", subtitle: "Finished in 2m 10s"))
        for (index, title) in ["Compile", "Run tests"].enumerated() {
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1, title: title, state: .running,
                                      progress: index == 0 ? 0.6 : nil, startedAt: .now - 89, updatedAt: .now))
        }
        try await hover("hover-jobs")
        try await details("panel-jobs")
        try await details("panel-opening", opening: true)
        // Coloured text: one failed and one finished job.
        for (index, state) in [ActivityState.failed, .succeeded].enumerated() {
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1, title: ["Deploy", "Lint"][index], state: state,
                                      startedAt: .now - 40, updatedAt: .now))
        }
        try await hover("hover-states")
        try await details("panel-states")
    }

    /// The same open song view, black and glass by turns, with a moving wave.
    /// WindowServer draws the glass, so its time counts too.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_Q24_COST"] != nil)) func cost() async throws {
        _ = NSApplication.shared
        let suite = "ArriveGlass-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        let studio = try Studio(folder: "/dev/null")
        studio.behind.kind = .colour
        defer { studio.backdrop.orderOut(nil); model.stop(); defaults.removePersistentDomain(forName: suite) }
        model.setSong(MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window", isPlaying: true, canControl: true))
        let placement = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
            left: CGRect(x: 0, y: 950, width: 663.5, height: 32), right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        func used() throws -> (own: Double, server: Double) {
            var usage = rusage()
            try #require(getrusage(RUSAGE_SELF, &usage) == 0)
            let own = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            let ps = Process(), pipe = Pipe()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-axo", "time=,comm="]
            ps.standardOutput = pipe
            try ps.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let line = try #require(text.split(separator: "\n").first { $0.hasSuffix("/WindowServer") })
            let time = try #require(line.split(separator: " ").first).split(separator: ":").compactMap { Double($0) }
            return (own, time.reduce(0) { $0 * 60 + $1 })
        }
        for (name, look, open) in [("black", nil, true), ("glass", GlassLook(tint: GlassLook.tint), true), ("glass", GlassLook(tint: GlassLook.tint), true),
                                   ("black", nil, true), ("closed", GlassLook(tint: GlassLook.tint), false)] as [(String, GlassLook?, Bool)] {
            let content = NotchButton.Content()
            content.placement = placement
            content.summary = Summary(model)
            content.snapshot = NotchPeek(model: model)
            content.look = look
            content.isOpen = open
            let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
            let panel = FloatingPanel(shadow: false)
            panel.activeLook = look != nil
            panel.setFrame(placement.windowFrame, display: false)
            panel.contentView = host
            defer { panel.orderOut(nil); panel.contentView = nil }
            host.synchronize()
            studio.place(panel)
            try await Task.sleep(for: .seconds(1))
            let before = try used(), start = ContinuousClock.now
            var step = 0.0
            while start.duration(to: .now) < .seconds(12) {
                step += 1
                if open { try #require(move(host, step) == 1) }
                try await Task.sleep(for: .milliseconds(33))
            }
            let after = try used(), wall = start.duration(to: .now) / .seconds(1)
            print(String(format: "Q24 cost %@ %.0f s: Arrive %.1f %%, WindowServer %.1f %%", name, wall,
                         100 * (after.own - before.own) / wall, 100 * (after.server - before.server) / wall))
        }
    }

    /// How many waves moved.
    @discardableResult private func move(_ view: NSView, _ step: Double) -> Int {
        (view as? WaveBars)?.levels((0..<5).map { Float(0.55 + 0.4 * sin(step / 3 + Double($0))) })
        return view.subviews.reduce(view is WaveBars ? 1 : 0) { $0 + move($1, step) }
    }
}
