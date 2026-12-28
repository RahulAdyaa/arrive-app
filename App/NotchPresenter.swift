import AppKit
import HubCore

/// Mouse movement only. Neither monitor consumes clicks or keyboard events.
private final class PointerMonitors {
    private var local: Any?
    private var global: Any?
    @MainActor init(receive: @escaping @MainActor (CGPoint) -> Void) {
        global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in
            receive(NSEvent.mouseLocation)
        }
        local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            receive(event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow)
            return event
        }
    }

    deinit {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
    }
}

@MainActor
final class NotchPanelPresenter {
    private let panel = FloatingPanel(shadow: false)
    private let content = NotchButton.Content()
    private let hover: NotchHover
    private let boost = DisplayPulse()
    private var cooldown: Task<Void, Never>?
    private weak var model: HubModel?
    private var compactRequested = false
    private var namesVisible = true
    private var monitors: PointerMonitors?
    private var resetting = false
    private var transitioning = false
    private var openLayout: NotchPeek.Layout?
    private var settle: Task<Void, Never>?
    private let speed: Double
    private let trackMouse: Bool
    private var wave: MusicWave?
    private var wavePoll: Task<Void, Never>?
    private var watchRest: Duration?
    private var workWings: WorkWings?
    var makeWork: () -> WorkWings = { WorkWings() }
    private var waveEnabled = false
    private var displayAsleep = false
    private var menuCheck: (screen: NSScreen, date: ContinuousClock.Instant, hidden: Bool)?
    var playerPID: (MusicSource) -> pid_t? = { $0.runningPID }
    var lowPower: () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    var currentEvent: NotchEvent? { hover.event }
    private(set) var handoffHeight: CGFloat = 0
    private let reduceMotion: () -> Bool
    private let look: @MainActor () -> GlassLook?
    var onViewLog: ((ActivityKey, NSRect, NSScreen) -> Void)?
    var onClick: ((NSRect, NSScreen) -> Void)?
    var detailsVisible: () -> Bool = { false }
    var menuHidden: (NSScreen) -> Bool = { NotchMenuVisibility.hiddenInFullScreen(on: $0) }

    private lazy var host: NotchHostingView = {
        let button = NotchButton(content: content, onPress: { [weak self] in
            self?.openDetails()
        }, onWait: { [weak self] in
            guard let self, let snapshot = self.content.peek, snapshot.canWait else { return }
            self.model?.waitForJobs(snapshot.selection)
            self.render()
        }, onToggleAlerts: { [weak self] in
            guard let self, let group = self.content.peek?.group, !group.isSettled,
                  group.members == self.model?.store.group?.members else { return }
            self.model?.toggleGroupAlerts()
            self.render()
        }, onViewLog: { [weak self] key in
            guard let self, self.content.peek?.logKeys.contains(key) == true else { return }
            self.openDetails(logKey: key)
        }, onReveal: { [weak self] key in
            guard let self, self.content.peek?.rows.contains(where: { $0.id == key && $0.canReveal }) == true
            else { return }
            self.model?.reveal(key)
        }, onOpen: { [weak self] key in
            guard let self, self.content.peek?.rows.contains(where: { $0.id == key }) == true else { return }
            self.openSource(key)
        }, onSong: { [weak self] player, command in
            guard let self, self.content.settled, self.content.peek?.player?.matches(player) == true else { return }
            self.model?.press(command, on: player)
        }, onOpenSong: { [weak self] player in
            guard let self, self.content.peek?.player?.matches(player) == true else { return }
            self.openPlayer(player)
        }, wave: model?.openWave, onNowPlayingOffer: { [weak self] accepted in
            guard let self, let model = self.model, self.content.settled,
                  self.content.peek?.offerNowPlaying == true, NotchPeek(model: model).offerNowPlaying else { return }
            self.resetPeek()
            if accepted { model.requestNowPlaying() }
            else { model.declineNowPlaying() }
        }, onPlayback: { [weak self] in
            guard let self, let model = self.model, self.content.settled,
                  self.content.peek?.offerPlayback == true, NotchPeek(model: model).offerPlayback else { return }
            self.resetPeek()
            model.requestPlayback()
        }, onSettings: { [weak self] issue in
            guard let self, let model = self.model, self.content.settled,
                  self.content.peek?.playbackHelp.contains(issue) == true,
                  model.playbackHelp.contains(issue) else { return }
            if model.openPlaybackSettings(issue) { self.resetPeek() }
            else { self.openDetails() }
        }, onAgent: { [weak self] id in
            // The rows can be read half a second before the motion settles,
            // so only a row that has just moved makes a click wait.
            guard let self, !self.content.agentsHold,
                  self.content.peek?.agents.contains(where: { $0.id == id }) == true else { return }
            if self.model?.agents.canAnswer(id) == true { self.openDetails(); return }
            guard self.model?.agents.open(id) == true else { return }
            self.resetPeek()
            self.syncWave()
        }, onConnect: { [weak self] accepted in
            guard let self, let model = self.model, self.content.settled, self.content.peek?.connect != nil else { return }
            if accepted {
                self.resetPeek()
                if self.content.peek?.stepLeft == nil { model.connectFound() } else { model.onSetup?() }
            } else {
                if let provider = self.content.peek?.stepLeft { model.agents.leaveStep(provider) }
                else { model.agents.declineUnconnected() }
                self.render()
            }
        })
        let host = NotchHostingView(rootView: button)
        model?.openWave.onChange = { [weak self] in self?.syncWave() }
        host.onViewLog = { [weak self] in
            guard let self, self.currentEvent?.hasLog == true else { return }
            self.openDetails(logKey: self.currentEvent?.key)
        }
        host.opensJob = { [weak self] in self?.model?.place($0) != nil }
        host.onOpenJob = { [weak self] in self?.openSource($0) }
        host.onOpenAgent = { [weak self] event in
            guard let self, !self.content.agentsHold, event == self.currentEvent, let id = event.agentID else { return }
            if event.kind == .agent, self.model?.agents.canAnswer(id) == true { self.openDetails(); return }
            guard self.model?.agents.open(id, waitingOnly: event.kind == .agent) == true else { return }
            self.resetPeek()
            self.syncWave()
        }
        host.onStopRing = { [weak self] in
            guard let self, let model = self.model, let ring = model.ringing,
                  self.currentEvent?.key == ring.key else { return }
            model.stopRinging()
        }
        host.onPointer = { [weak self] point in self?.pointer(at: point) }
        return host
    }()

    init(model: HubModel? = nil,
         reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         speed: Double = 1, trackMouse: Bool = true, wave: MusicWave? = nil,
         look: @escaping @MainActor () -> GlassLook? = { .system }) {
        self.look = look
        self.wave = wave
        hover = NotchHover(speed: speed)
        self.speed = speed
        self.trackMouse = trackMouse
        self.model = model
        self.reduceMotion = reduceMotion
        panel.activeLook = GlassLook.available
        panel.contentView = host
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        hover.onChange = { [weak self] in self?.render() }
        hover.onPrepare = { [weak self] in
            guard let self else { return }
            self.refreshLook()
            self.host.prepareEvent($0)
        }
        hover.canPresent = { [weak self] event in
            guard let self, let model = self.model, !model.hideNotch, !self.detailsVisible(),
                  self.panel.isVisible, let screen = self.panel.screen else { return false }
            if event.kind == .running, let key = event.key, !model.active.contains(key) { return false }
            if event.kind == .usage {
                return !self.menuHidden(screen) && model.agents.usage.stillCurrent(event)
            }
            if event.kind == .agentFinished {
                return !self.menuHidden(screen) && model.agents.rows.contains {
                    $0.id == event.agentID && $0.groupKey == event.key && $0.state == .finished
                }
            }
            if event.kind == .group {
                guard let group = model.store.group, !group.isSettled,
                      NotchEvent(group: group, model: model) == event else { return false }
            }
            return event.important || !self.menuHidden(screen)
        }
        hover.onIntent = { [weak self] warming in
            guard let self else { return }
            if warming {
                self.warmDisplay()
                self.refreshLook()
                self.host.prepareGlass()
            } else if !self.transitioning {
                self.stopBoost()
                self.host.dropGlass()
            }
        }
    }

    /// The panel if the source is gone, so that no click is for nothing.
    private func openSource(_ key: ActivityKey) {
        if model?.open(key) == true { resetPeek(); syncWave() } else { openDetails(logKey: nil) }
    }

    private func openPlayer(_ player: SongPlayer) {
        if model?.open(player) == true { resetPeek(); syncWave() } else { openDetails() }
    }

    /// A click on what the closed notch shows beside the camera.
    func pressWings(music: Bool) {
        guard let model, content.placement != nil, !content.isOpen, !detailsVisible() else { return }
        if music {
            if let player = model.player { openPlayer(player) } else { openDetails() }
            return
        }
        let working = model.agents.rows.filter { $0.state == .working }
        // While another waits, nobody knows which of the two was meant.
        if working.count == 1, model.agents.waiting.isEmpty, model.agents.open(working[0].id) { syncWave() } else { openDetails() }
    }

    private func openDetails(logKey: ActivityKey? = nil) {
        guard let screen = panel.screen, let placement = content.placement else { return }
        handoffHeight = content.peek?.height ?? (currentEvent == nil ? 0 : placement.wings.depth)
        resetPeek()
        defer { handoffHeight = 0 }
        if let logKey, let onViewLog { onViewLog(logKey, placement.frame, screen) }
        else { onClick?(placement.frame, screen) }
    }

    private func warmDisplay() {
        cooldown?.cancel()
        cooldown = nil
        guard let screen = panel.screen else { return }
        boost.start(on: screen, atMaximumRate: true)
    }

    private func stopBoost() {
        cooldown?.cancel()
        cooldown = nil
        boost.stop()
    }

    private func coolDisplay() {
        cooldown?.cancel()
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            guard let self, !Task.isCancelled, !self.hover.hasIntent else { return }
            self.boost.stop()
            self.cooldown = nil
        }
    }

    private func pointer(at point: NSPoint?) {
        guard let placement = content.placement, panel.isVisible, !detailsVisible(), model != nil else {
            hover.pointer(inside: false)
            return
        }
        let inside = point.map { p in
            // The closing window already passes clicks through. Its visible
            // edge can still catch a returning pointer and reverse the spring.
            placement.acceptsHover(at: p) ||
                (model?.agents.waiting.isEmpty == false && placement.acceptsAgentMark(at: p)) ||
                ((content.isOpen || currentEvent != nil || transitioning) && host.containsSurface(p))
        } ?? false
        // Reverse a half-open spring directly. Once settled, retain the
        // normal exit grace while crossing rows and rounded corners.
        let pill = inside && currentEvent != nil && point.map { host.overPill($0) || host.overCard($0) } == true
        // The window is larger than the black shape. Around it, clicks belong
        // to the menu bar and the apps below.
        if (content.isOpen || currentEvent != nil) && panel.ignoresMouseEvents == inside {
            panel.ignoresMouseEvents = !inside
        }
        hover.pointer(inside: inside, reversing: transitioning, overPill: pill)
    }

    func enqueue(_ event: NotchEvent) {
        guard let model, !model.hideNotch, !detailsVisible() else { return }
        // A start or a very fast completion may precede the first batched
        // model publication. Use the current data to mount the panel.
        if !panel.isVisible { refresh(summary: Summary(model), visible: model.showNotch) }
        guard panel.isVisible, let screen = panel.screen else { return }
        if !event.important && menuHidden(screen) { return }
        if event.kind == .agent { hover.updateAttention(event, announce: true) }
        else { hover.enqueue(event) }
    }

    // Launch and background wakes can occur without a screen-sleep
    // notification. Check the actual notch display at those boundaries.
    func checkDisplayPower(screens: [NSScreen] = NSScreen.screens,
                           asleep: (CGDirectDisplayID) -> boolean_t = CGDisplayIsAsleep) {
        guard let screen = screens.first(where: { NotchPlacement(screen: $0) != nil }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            model?.setSoundDisplay(available: false)
            return
        }
        displayAsleep = asleep(number.uint32Value) != 0
        model?.setSoundDisplay(available: !displayAsleep)
    }

    func setDisplayAsleep(_ asleep: Bool) {
        displayAsleep = asleep
        model?.setSoundDisplay(available: content.placement != nil && !asleep)
        refreshWave()
    }

    func retryWave() {
        wave?.retry()
        refreshWave()
    }

    func refreshWave() {
        menuCheck = nil
        syncWave()
    }

    func disableWave() {
        watch(every: nil)
        menuCheck = nil
        if waveEnabled { wave?.disable() }
        waveEnabled = false
        workWings?.hide(animated: false)
    }

    /// While something is beside the camera, look now and then whether a full
    /// screen has hidden the menu bar.
    private func watch(every rest: Duration?) {
        guard rest != watchRest else { return }
        watchRest = rest
        wavePoll?.cancel()
        wavePoll = rest.map { rest in
            Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: rest) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.syncWave()
                }
            }
        }
    }

    private func syncWave() {
        let waiting = model?.agents.waiting.isEmpty == false
        host.showAttention(waiting && hover.state == .compact && !detailsVisible() && !displayAsleep)
        guard let model, !model.hideNotch, let placement = content.placement, panel.isVisible,
              let screen = panel.screen, !displayAsleep, !model.systemAsleep else {
            disableWave()
            return
        }
        let sign = WorkSign(model.agents.rows), music = model.showsWave
        if !music && waveEnabled { disableWave() }
        guard music || sign != nil else {
            watch(every: nil)
            workWings?.hide(animated: true)
            return
        }
        var covered = waiting || hover.state != .compact || transitioning || settle != nil ||
            content.isOpen || detailsVisible() || model.ringing != nil
        if !covered {
            // Auto-hiding a full-screen menu need not change spaces. Bound
            // window-list queries independently of incoming job publications.
            if let check = menuCheck, check.screen === screen, check.date.duration(to: .now) < .seconds(1) {
                covered = check.hidden
            } else {
                covered = menuHidden(screen)
                menuCheck = (screen, .now, covered)
            }
        }
        let playing = music && (model.sound != nil || model.song?.isPlaying == true)
        if music { syncMusic(model, placement, playing: playing, covered: covered, sign: sign) }
        if let sign, !covered, !(music && wave?.isVisible == true) {
            let wings = workWings ?? makeWork()
            workWings = wings
            wings.onPress = { [weak self] in self?.pressWings(music: false) }
            wings.show(placement: placement, sign: sign, still: reduceMotion() || lowPower())
        } else {
            workWings?.hide(animated: true)
        }
        watch(every: playing ? .seconds(1) : sign != nil ? .seconds(3) : nil)
    }

    private func syncMusic(_ model: HubModel, _ placement: NotchPlacement, playing: Bool, covered: Bool, sign: WorkSign?) {
        if wave == nil {
            let sampler = WaveCapture()
            sampler.accessChanged = { [weak model] access in
                guard let model, model.showMusicWave, !model.showAnySound else { return }
                model.updateAudioAccess(access)
            }
            let wings = WaveWings()
            wings.onPress = { [weak self] in self?.pressWings(music: true) }
            wave = MusicWave(surface: wings, sampler: sampler)
        }
        waveEnabled = true
        wave?.onHide = { [weak self] in self?.syncWave() }
        let player: WavePlayer?
        if let sound = model.sound {
            player = WavePlayer(source: .other, pid: sound.pid, sound: sound)
        } else if let song = model.song {
            player = playerPID(song.source).map { WavePlayer(source: song.source.wave, pid: $0) }
        } else { player = nil }
        wave?.setWork(sign)
        wave?.update(player: player, playing: playing, placement: placement,
                     covered: covered, reduceMotion: reduceMotion(), lowPower: lowPower(),
                     shared: model.showAnySound ? model.soundMonitor : nil, cover: model.cover, view: model.openWave.bars)
    }

    func updateRing() {
        defer { syncWave() }
        guard let model, !model.hideNotch, panel.isVisible, !detailsVisible() else {
            hover.setRing(nil)
            return
        }
        hover.setRing(model.ringing)
    }

    func resetPeek() {
        settle?.cancel()
        settle = nil
        stopBoost()
        resetting = true
        hover.reset()
        resetting = false
        panel.ignoresMouseEvents = true
        content.isOpen = false
        model?.setListVisible(.hover, false)
        openLayout = nil
        content.settled = false
        transitioning = false
        if !compactRequested { hide() }
        host.synchronize()
    }

    private func hide() {
        monitors = nil
        panel.ignoresMouseEvents = true
        if panel.isVisible { panel.orderOut(nil) }
        content.placement = nil
        content.snapshot = nil
        disableWave()
    }

    func refresh(summary: Summary, visible: Bool, screens: [NSScreen] = NSScreen.screens) {
        // A hover, alarm or full-screen window can cover a usable display.
        // Only losing the notch or putting the display to sleep ends capture.
        let placement = screens.lazy.compactMap { NotchPlacement(screen: $0) }.first
        model?.setSoundDisplay(available: placement != nil && !displayAsleep)
        // A stretch or pointer warmup can defer the normal snapshot refresh.
        // Drop old titles even when the player quits during that interval.
        if let model, content.snapshot?.agents != Array(model.agents.rows.prefix(3)),
           !content.isOpen, content.snapshot != nil {
            content.snapshot = NotchPeek(model: model, keeping: openLayout)
        }
        if let model, let old = content.snapshot?.player, old.hasTitle, model.player?.title != old.title {
            // The layout stays, so this never resizes an open surface.
            content.snapshot = NotchPeek(model: model, keeping: openLayout)
        }
        if let model, namesVisible != model.showDownloadFileNames {
            // Hover snapshots and pending event subtitles can contain names.
            namesVisible = model.showDownloadFileNames
            if !namesVisible { resetPeek() }
        }
        compactRequested = visible
        let holding = hover.busy && model?.hideNotch == false && model?.visible.isEmpty == false
        guard (visible || holding), let next = placement else {
            guard content.placement != nil else { return }
            compactRequested = false
            resetPeek()
            return
        }
        let moved = content.placement != next
        if moved {
            resetPeek()
            content.placement = next
            if panel.frame != next.windowFrame {
                panel.setFrame(next.windowFrame, display: false)
            }
        }
        if content.summary != summary { content.summary = summary }
        let reduced = reduceMotion()
        if moved || content.reduceMotion != reduced {
            settle?.cancel()
            settle = nil
            stopBoost()
            content.reduceMotion = reduced
            host.synchronize(event: currentEvent)
            if transitioning { hover.motionFinished() }
            transitioning = false
            if !content.isOpen { openLayout = nil }
            content.settled = content.isOpen
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        if monitors == nil && trackMouse && model != nil {
            monitors = PointerMonitors { [weak self] in self?.pointer(at: $0) }
        }
        updateRing()
        if let model { hover.updateAttention(NotchEvent(waiting: model.agents.alertRows)) }
        render()
    }

    private func render() {
        guard !resetting, content.placement != nil else { return }
        defer { syncWave() }
        let event = currentEvent
        if let event, let previous = host.event {
            if previous != event { host.replaceEvent(event, speed: speed) }
            return
        }
        let peek = hover.state == .peek ? model.map { NotchPeek(model: $0, keeping: openLayout) } : nil
        if let peek { openLayout = peek.layout }
        let opening = peek != nil
        model?.setListVisible(.hover, opening)
        let reduced = reduceMotion()
        if event == nil && host.event == nil && opening == content.isOpen {
            if !opening {
                if !transitioning && settle == nil && !hover.hasIntent { prepareRows() }
                return
            }
            guard content.peek != peek else { return }
        }
        let resizing = content.isOpen && opening
        // Defer same-size data changes until the current motion settles.
        if resizing, content.peek?.height == peek?.height, content.peek?.cardHeight == peek?.cardHeight {
            guard !transitioning, settle == nil else { return }
            content.snapshot = peek
            return
        }
        if content.reduceMotion != reduced {
            content.reduceMotion = reduced
            host.synchronize()
        }
        settle?.cancel()
        settle = nil
        warmDisplay()
        transitioning = true
        // While it closes, the notch keeps the look it opened with.
        if opening || event != nil { content.look = look() }
        if content.settled { content.settled = false }
        if opening {
            content.opened = .now
            content.displayDate = .now
        }
        panel.ignoresMouseEvents = !opening && event == nil
        if let peek, content.snapshot != peek { content.snapshot = peek }
        if content.isOpen != opening { content.isOpen = opening }
        host.animate(speed: speed, event: event) { [weak self] in
            guard let self else { return }
            self.transitioning = false
            if !opening {
                self.openLayout = nil
                self.model?.agents.findAgents()
                self.model?.agents.checkCodex()
            }
            self.coolDisplay()
            self.hover.motionFinished()
            // Leave the final spring frame free of SwiftUI and mask changes.
            // A reversal, screen change or reset cancels this work.
            self.settle = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(120)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                self.settle = nil
                defer { self.syncWave() }
                self.host.finishReveal()
                if opening {
                    self.content.settled = true
                    self.render()
                } else if self.hover.busy {
                    return
                } else if self.compactRequested {
                    self.prepareRows()
                } else {
                    self.hide()
                }
            }
        }
    }

    /// Only while closed. An open or closing notch keeps the look it has.
    private func refreshLook() {
        guard !transitioning, !content.isOpen, host.event == nil else { return }
        let next = look()
        if content.look != next { content.look = next }
    }

    private func prepareRows() {
        guard !hover.busy, let model else { return }
        let snapshot = NotchPeek(model: model)
        content.look = look()
        if content.snapshot != snapshot { content.snapshot = snapshot }
    }

    #if DEBUG
    func finishPreviewEvent() { hover.advance() }
    var requestingHighRate: Bool { boost.running }
    func setPreviewOpen(_ open: Bool) { hover.setPreviewOpen(open) }
    /// With the real dwell, unlike `setPreviewOpen`.
    func setPreviewPointer(inside: Bool) { hover.pointer(inside: inside) }
    #endif
}
