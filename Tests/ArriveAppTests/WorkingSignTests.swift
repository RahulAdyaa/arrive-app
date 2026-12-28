import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// Only made-up agents, songs and screens.
@MainActor struct WorkingSignTests {
    private func model(_ agents: [AgentProvider] = [.claude, .codex, .antigravity], music: Bool = false,
                       tracker: AgentTracker? = nil, _ body: (HubModel, UserDefaults) throws -> Void) throws {
        _ = NSApplication.shared
        let suite = "ArriveWorking-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(agents.map(\.rawValue), forKey: "agentProviders")
        defaults.set(true, forKey: "declinedPlayback")
        defaults.set(music, forKey: "showMusic")
        defaults.set(music, forKey: "showMusicWave")
        let model = HubModel(defaults: defaults, agentTracker: tracker)
        model.agents.chime = {}
        model.agents.isFrontmost = { _ in false }
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        try body(model, defaults)
    }

    private func send(_ model: HubModel, _ provider: AgentProvider, _ event: String = "UserPromptSubmit",
                      session: String = "a", at: Date = .now, tool: String? = nil) {
        model.agents.receive(AgentPacket(provider: provider, session: session, event: event, at: at,
                                         owner: getpid(), project: "weather-app", tool: tool))
    }

    private func camera() throws -> NotchPlacement {
        _ = NSApplication.shared
        return try #require(NotchPlacement(
            display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
            left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
            right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    // MARK: What it says

    @Test func signNamesOneAgentAndCountsSeveral() throws {
        try model { model, _ in
            #expect(WorkSign(model.agents.rows) == nil)
            send(model, .antigravity)
            var sign = try #require(WorkSign(model.agents.rows))
            #expect(sign.provider == .antigravity && sign.number == nil)
            #expect(sign.label == "Antigravity is working")
            send(model, .antigravity, session: "b")
            sign = try #require(WorkSign(model.agents.rows))
            #expect(sign.provider == .antigravity && sign.number == "2" && sign.label == "2 agents are working")
            send(model, .claude)
            sign = try #require(WorkSign(model.agents.rows))
            #expect(sign.provider == nil && sign.number == "3")
            for index in 0..<9 { send(model, .codex, session: "more\(index)") }
            #expect(WorkSign(model.agents.rows)?.number == "9+")
        }
    }

    @Test func signEndsWithTheTurnAndWaitingIsNotWorking() throws {
        try model { model, _ in
            send(model, .claude, at: .now - 5)
            #expect(Summary(model).work?.provider == .claude)
            send(model, .claude, "PreToolUse", at: .now - 4, tool: "AskUserQuestion")
            #expect(model.agents.waiting.count == 1)
            #expect(Summary(model).work == nil && WorkSign(model.agents.rows) == nil)
            send(model, .claude, "Stop", at: .now)
            #expect(Summary(model).work == nil)
        }
    }

    @Test func staleNewsEndsTheSign() throws {
        var now = Date()
        let tracker = AgentTracker(automatic: false, now: { now }, birth: { _ in 1 }, children: { _ in [] }, list: { _, reply in reply(nil) })
        try model([.zcode], tracker: tracker) { model, _ in
            send(model, .zcode, at: now)
            now += 290
            tracker.tick()
            #expect(WorkSign(model.agents.rows)?.provider == .zcode)
            now += 15
            tracker.tick()
            #expect(model.agents.rows.first?.state == .quiet)
            #expect(WorkSign(model.agents.rows) == nil)
        }
    }

    @Test func oneWaitingAgentHidesTheOthersWork() throws {
        try model { model, _ in
            send(model, .codex)
            send(model, .claude, "PreToolUse", at: .now - 1, tool: "AskUserQuestion")
            let summary = Summary(model)
            #expect(summary.waitingCount == 1 && summary.work == nil)
        }
    }

    // MARK: The wings

    @Test func wingsShowBadgeAndDotsAndLetClicksThrough() throws {
        let place = try camera(), wings = WorkWings(orderFront: false)
        let sign = WorkSign(provider: .claude, count: 1)
        wings.show(placement: place, sign: sign, still: false)
        defer { wings.hide(animated: false) }
        #expect(wings.panel.ignoresMouseEvents && !wings.panel.canBecomeKey && wings.panel.level == .statusBar)
        let frame = wings.body.frame.offsetBy(dx: wings.panel.frame.minX, dy: wings.panel.frame.minY)
        #expect(frame == place.frame.insetBy(dx: -34, dy: 0))
        // Both stay in their own wing, clear of the camera.
        #expect(wings.badge.contents != nil && wings.badge.frame.minX >= 6 && wings.badge.frame.maxX <= 28)
        #expect(wings.dots.count == 3)
        for dot in wings.dots { #expect(dot.frame.minX >= frame.width - 28 && dot.frame.maxX <= frame.width - 6) }
        #expect(wings.dots.allSatisfy { $0.animation(forKey: "work") != nil })

        wings.show(placement: place, sign: sign, still: true)
        #expect(wings.dots.allSatisfy { $0.animation(forKey: "work") == nil })
        wings.show(placement: place, sign: sign, still: false)
        #expect(wings.dots.allSatisfy { $0.animation(forKey: "work") != nil })
        // Nothing keeps moving behind a closed sign.
        wings.hide(animated: false)
        #expect(wings.sign == nil && wings.dots.allSatisfy { $0.animation(forKey: "work") == nil })
        #expect(!wings.panel.isVisible)
    }

    @Test func musicKeepsItsPlaceAndTheBadgeSitsOnTheCover() throws {
        let place = try camera(), wings = WaveWings(orderFront: false)
        wings.show(placement: place, source: .spotify, paused: false, reduceMotion: false)
        defer { wings.hide(animated: false) }
        let body = wings.body.frame, art = wings.art.frame, bars = wings.bars.map(\.position)
        #expect(wings.badge.isHidden)
        wings.setWork(WorkSign(provider: .antigravity, count: 1))
        #expect(!wings.badge.isHidden && wings.badge.contents != nil)
        #expect(wings.body.frame == body && wings.art.frame == art && wings.bars.map(\.position) == bars)
        #expect(wings.badge.frame.intersects(art))
        #expect(wings.badge.frame.maxX <= 34 && wings.badge.frame.minY >= 1)
        #expect(wings.badge.animationKeys()?.isEmpty != false)
        wings.setWork(nil)
        #expect(wings.badge.isHidden)
    }

    @Test func presenterShowsOneSignAtATime() throws {
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        try model(music: true) { music, _ in
            let spy = WaveSpy(), wave = MusicWave(surface: spy, sampler: spy, pauseDuration: .milliseconds(1))
            var hidden = false, details = false, low = false, reduced = false
            let notch = NotchPanelPresenter(model: music, reduceMotion: { reduced }, trackMouse: false, wave: wave)
            let wings = WorkWings(orderFront: false)
            notch.makeWork = { wings }
            notch.menuHidden = { _ in hidden }
            notch.detailsVisible = { details }
            notch.lowPower = { low }
            notch.playerPID = { _ in 42 }
            defer { notch.refresh(summary: Summary(music), visible: false, screens: []) }
            @MainActor func refresh() { notch.refresh(summary: Summary(music), visible: true, screens: [screen]) }
            refresh()
            #expect(wings.sign == nil)

            send(music, .claude, at: .now - 5)
            refresh()
            #expect(wings.sign?.provider == .claude && !spy.visible)
            for value in [true, false] {
                low = value
                notch.refreshWave()
                #expect(wings.still == value)
                low = false
                reduced = value
                notch.refreshWave()
                #expect(wings.still == value)
                reduced = false
            }
            // Everything that covers the wave covers the sign.
            hidden = true; notch.refreshWave()
            #expect(wings.sign == nil)
            hidden = false; notch.refreshWave()
            #expect(wings.sign != nil)
            details = true; notch.refreshWave()
            #expect(wings.sign == nil)
            details = false; notch.setDisplayAsleep(true)
            #expect(wings.sign == nil)
            notch.setDisplayAsleep(false)
            #expect(wings.sign != nil)

            // With music, the badge moves to the cover.
            @MainActor func song(_ playing: Bool) {
                music.setSong(MusicTrack(source: .spotify, title: "Demo", artist: "Fixture", isPlaying: playing, canControl: false))
                refresh()
            }
            song(true)
            #expect(spy.visible && spy.work?.provider == .claude && wings.sign == nil)

            // Somebody is needed: neither of them, only the dot.
            send(music, .claude, "PreToolUse", at: .now - 4, tool: "AskUserQuestion")
            refresh()
            #expect(!spy.visible && wings.sign == nil)
            send(music, .claude, "PostToolUse", at: .now - 3, tool: "AskUserQuestion")
            refresh()
            #expect(spy.visible && spy.work != nil && wings.sign == nil)
            send(music, .claude, "Stop", at: .now - 2)
            refresh()
            #expect(spy.visible && spy.work == nil && wings.sign == nil)
        }
    }

    /// The music leaves three seconds after a pause. The agent still works.
    @Test func signComesBackWhenPausedMusicLeaves() async throws {
        let place = try camera(), spy = WaveSpy()
        let wave = MusicWave(surface: spy, sampler: spy, pauseDuration: .milliseconds(1))
        var changes = 0
        wave.onHide = { changes += 1 }
        func play(_ playing: Bool) {
            wave.update(player: WavePlayer(source: .spotify, pid: 1), playing: playing, placement: place,
                        covered: false, reduceMotion: false, lowPower: false)
        }
        play(true)
        #expect(wave.isVisible && changes == 0)
        play(false)
        #expect(wave.isVisible)
        for _ in 0..<200 where changes == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(changes == 1 && !wave.isVisible)
    }

    // MARK: Without a notch

    @Test func menuBarItemShowsTheBadgeOnlyWithoutANotch() throws {
        try model { model, _ in
            let menu = MenuBarPresenter()
            defer { NSStatusBar.system.removeStatusItem(menu.item) }
            menu.refresh(Summary(model), screens: [])
            let plain = try #require(menu.item.button?.image?.size)
            send(model, .claude)
            menu.refresh(Summary(model), screens: [])
            let button = try #require(menu.item.button)
            #expect(try #require(button.image).size.width > plain.width + 10)
            #expect(button.image?.isTemplate == true && button.title == "")
            #expect(button.toolTip == "Arrive · Claude is working")
            #expect(button.accessibilityValue() as? String == "Claude is working")

            let now = Date()
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1, title: "make",
                                      state: .running, startedAt: now, updatedAt: now))
            menu.refresh(Summary(model), screens: [])
            #expect(button.toolTip == "Arrive · 1 running, Claude is working")
            let both = try #require(button.image).size.width
            send(model, .claude, "Stop", at: .now + 1)
            menu.refresh(Summary(model), screens: [])
            #expect(button.title == "1" && button.toolTip == "Arrive · 1 running")
            #expect(try #require(button.image).size.width < both)
        }
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        try model { model, _ in
            let menu = MenuBarPresenter()
            defer { NSStatusBar.system.removeStatusItem(menu.item) }
            menu.refresh(Summary(model), screens: [screen])
            let plain = try #require(menu.item.button?.image?.size)
            send(model, .claude)
            menu.refresh(Summary(model), screens: [screen])
            #expect(menu.item.button?.image?.size == plain)
            // The notch panel is hidden, so the menu bar takes over.
            menu.refresh(Summary(model), notchEnabled: false, screens: [screen])
            #expect(try #require(menu.item.button?.image?.size.width) > plain.width + 10)
        }
    }

    // MARK: Not connected yet

    @Test func lineNamesWhatIsFoundAndStaysAwayOnceDeclined() throws {
        try model([.claude]) { model, defaults in
            let hub = model.agents
            #expect(NotchPeek(model: model).connect == nil)
            hub.finder = { [.claude, .antigravity] }
            hub.findAgents()
            #expect(hub.unconnected == [.antigravity])
            let plain = NotchPeek(model: model)
            #expect(plain.connect == "Antigravity isn’t connected" && plain.layout.connect)
            #expect(plain.height <= NotchPeek.maximumHeight)
            hub.declineUnconnected()
            #expect(hub.unconnected.isEmpty && NotchPeek(model: model).connect == nil)
            #expect(NotchPeek(model: model).height == plain.height - 24)

            // For good, also after a restart. A new agent gets its own line.
            let next = AgentHub(defaults: defaults)
            defer { next.stop() }
            next.finder = { [.claude, .antigravity, .zcode] }
            next.findAgents()
            #expect(next.unconnected == [.zcode])
            next.finder = { [.claude, .zcode, .opencode] }
            next.findAgents()
            #expect(next.unconnected == [.zcode], "It looks at most every ten minutes.")
            next.finder = { [.claude, .zcode, .opencode] }
            next.findAgents(at: .now + 601)
            #expect(next.unconnected == [.zcode, .opencode])
            #expect(AgentHub.unconnectedLine(next.unconnected) == "ZCode and OpenCode aren’t connected")
            #expect(AgentHub.unconnectedLine([.zcode, .opencode, .antigravity]) == "ZCode and 2 more aren’t connected")
        }
    }

    @Test func lineNeverMakesTheNotchTaller() throws {
        try model(music: true) { model, _ in
            for (index, provider) in [AgentProvider.claude, .codex, .antigravity, .claude].enumerated() {
                send(model, provider, session: "s\(index)")
            }
            model.agents.finder = { [.zcode] }
            model.agents.findAgents()
            let song = MusicTrack(source: .spotify, title: "Demo", artist: "Fixture", isPlaying: true, canControl: true)
            #expect(NotchPeek(model: model).agents.count == 2 && NotchPeek(model: model).extraAgents == 2)
            #expect(NotchPeek(model: model).height <= NotchPeek.maximumHeight)
            model.setSong(song)
            #expect(NotchPeek(model: model).layout.music == .song)
            #expect(NotchPeek(model: model).height <= NotchPeek.maximumHeight)
        }
    }

    @Test func untickedAndDisconnectedAgentsCountAsDeclined() throws {
        try model([.claude]) { model, _ in
            model.agents.finder = { [.claude, .antigravity, .zcode] }
            model.agents.findAgents()
            let choices = SetupChoices(found: [.claude, .antigravity, .zcode], first: false)
            choices.agents = [.claude]
            model.agents.decline(choices.skipped(model))
            #expect(model.agents.unconnected.isEmpty)
        }
    }

    // MARK: Honest states

    @Test func statusSaysOnlyWhatWasSeen() throws {
        try model { model, defaults in
            let hub = model.agents
            #expect(hub.status(.codex) == "No task seen yet. In Codex, open Settings → Hooks → User config and click Trust all.")
            #expect(hub.status(.antigravity) == "No task seen yet. Quit and reopen Antigravity.")
            #expect(hub.status(.zcode) == "Off")
            send(model, .codex)
            #expect(hub.status(.codex).hasPrefix("Connected"))
            let next = AgentHub(defaults: defaults)
            defer { next.stop() }
            #expect(next.status(.codex) == "No task seen since Arrive opened.")
        }
    }

    // MARK: Pictures

    /// Only made-up data and the app's own layers, never the screen.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_SIGN_PICTURES"] != nil))
    func pictures() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ARRIVE_SIGN_PICTURES"]), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let place = try camera(), work = WorkWings(orderFront: false), wave = WaveWings(orderFront: false)
        defer { work.hide(animated: false); wave.hide(animated: false) }
        let one = WorkSign(provider: .antigravity, count: 1), two = WorkSign(provider: nil, count: 2)
        let cover = NSImage(size: CGSize(width: 44, height: 44), flipped: false) { box in
            NSGradient(colors: [.systemPink, .systemIndigo])!.draw(in: box, angle: 60)
            return true
        }
        wave.show(placement: place, source: .spotify, paused: false, reduceMotion: true)
        wave.setCover(try #require(SongCover(data: try #require(cover.tiffRepresentation))))
        await wave.waitForIcon()

        for dark in [true, false] {
            let end = dark ? "-dark-menu-bar.png" : "-light-menu-bar.png"
            for (name, sign) in [("working", one), ("two-agents", two), ("two-of-the-same", WorkSign(provider: .claude, count: 2))] {
                work.show(placement: place, sign: sign, still: true)
                // One moment of the slow light that runs through the dots.
                for (dot, light) in zip(work.dots, [0.45, 1, 0.5] as [Float]) { dot.opacity = light }
                try save(work.body, folder.appendingPathComponent(name + end), dark)
            }
            for (name, sign) in [("working-with-music", one), ("two-agents-with-music", two)] {
                wave.setWork(sign)
                try save(wave.body, folder.appendingPathComponent(name + end), dark)
            }
            // The real resting layers with the dot.
            let content = NotchButton.Content()
            content.placement = place
            let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
            host.frame = CGRect(origin: .zero, size: place.windowFrame.size)
            let panel = FloatingPanel(shadow: false)
            panel.setFrame(place.windowFrame, display: false)
            panel.contentView = host
            host.synchronize()
            host.showAttention(true)
            try save(try #require(host.layer), folder.appendingPathComponent("needs-input" + end), dark)
            panel.contentView = nil
        }
        try model { model, _ in
            let menu = MenuBarPresenter()
            defer { NSStatusBar.system.removeStatusItem(menu.item) }
            for (name, provider) in [("menu-bar-item", AgentProvider.claude), ("menu-bar-item-two", .codex)] {
                send(model, provider)
                menu.refresh(Summary(model), screens: [])
                let image = try #require(menu.item.button?.image)
                for dark in [true, false] {
                    let context = try canvas(CGSize(width: 90, height: 24), dark)
                    var box = CGRect(origin: .zero, size: image.size)
                    let mask = try #require(image.cgImage(forProposedRect: &box, context: nil, hints: [.ctm: AffineTransform(scale: 2)]))
                    let target = CGRect(x: 45 - image.size.width / 2, y: 12 - image.size.height / 2, width: image.size.width, height: image.size.height)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    context.draw(mask, in: target)
                    context.setBlendMode(.sourceIn)
                    context.setFillColor(CGColor(gray: dark ? 1 : 0, alpha: 0.9))
                    context.fill(target)
                    context.endTransparencyLayer()
                    try write(context, folder.appendingPathComponent(name + (dark ? "-dark-menu-bar.png" : "-light-menu-bar.png")))
                }
            }
        }
    }

    /// The open notch, solid black, with the line at the bottom.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_SIGN_PICTURES"] != nil))
    func linePictures() throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ARRIVE_SIGN_PICTURES"]), isDirectory: true)
        let place = try camera()
        for name in ["connect-line-empty", "connect-line-agent", "connect-line-music", "connect-line-agent-and-music", "connect-line-several"] {
            try model([.claude], music: true) { model, _ in
                let found: [AgentProvider] = name.hasSuffix("several") ? [.antigravity, .zcode, .opencode] : [.antigravity]
                model.agents.finder = { found }
                model.agents.findAgents()
                if name.contains("agent") || name.hasSuffix("several") { send(model, .claude, at: .now - 72) }
                if name.contains("music") {
                    model.setSong(MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window", isPlaying: true, canControl: true))
                }
                let content = NotchButton.Content()
                content.placement = place
                content.summary = Summary(model)
                content.snapshot = NotchPeek(model: model)
                content.displayDate = .now
                content.isOpen = true
                let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
                let panel = FloatingPanel(shadow: false)
                panel.setFrame(place.windowFrame, display: false)
                host.frame = CGRect(origin: .zero, size: place.windowFrame.size)
                panel.contentView = host
                defer { panel.contentView = nil }
                host.synchronize()
                host.layoutSubtreeIfNeeded()
                let size = host.bounds.size, path = try #require(host.presentedPath)
                #expect(path.boundingBoxOfPath.height <= 32 + NotchPeek.maximumHeight)
                let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                image.size = size
                host.cacheDisplay(in: host.bounds, to: image)
                let context = try canvas(size, false)
                context.saveGState()
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                context.addPath(path)
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fillPath()
                context.restoreGState()
                context.draw(try #require(image.cgImage), in: CGRect(origin: .zero, size: size))
                try write(context, folder.appendingPathComponent(name + ".png"))
            }
        }
    }

    private func canvas(_ size: CGSize, _ dark: Bool) throws -> CGContext {
        let context = try #require(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        context.setFillColor(CGColor(gray: dark ? 0.17 : 0.93, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        return context
    }

    private func write(_ context: CGContext, _ file: URL) throws {
        let png = NSBitmapImageRep(cgImage: try #require(context.makeImage())).representation(using: .png, properties: [:])
        try #require(png).write(to: file)
    }

    private func save(_ layer: CALayer, _ file: URL, _ dark: Bool) throws {
        let context = try canvas(CGSize(width: 320, height: 48), dark)
        context.translateBy(x: 160 - layer.bounds.width / 2, y: 48 - layer.bounds.height)
        layer.render(in: context)
        try write(context, file)
    }
}

@MainActor private final class WaveSpy: WaveSampling, WaveSurface {
    var visible = false
    var work: WorkSign?
    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {}
    func stop() {}
    func reset() {}
    func setWork(_ sign: WorkSign?) { work = sign }
    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool) { visible = true }
    func hide(animated: Bool) { visible = false }
    func levels(_ values: [Float]?) {}
}
