import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class SetupFixture {
    let suite = "ArriveSetup-" + UUID().uuidString
    let input = PermissionInput()
    let music = MusicMonitor(running: { _ in nil }, send: { _, _, _ in
        Issue.record("Setup must not send commands to a player")
        return nil
    })
    let defaults: UserDefaults
    let model: HubModel
    let paths: HubPaths

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        model = HubModel(defaults: defaults, musicMonitor: music, soundMonitor: SoundMonitor(input: input),
                         songGap: .zero)
        model.paths = paths
        model.setSoundDisplay(available: true)
    }

    func close() {
        model.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: paths.directory)
    }
}

@MainActor struct PlaybackSetupTests {
    @Test func theOfferOpensSetupAndTurnOnStartsOnlyOneObserver() throws {
        guard #available(macOS 14.2, *) else { return }
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        #expect(model.beginFirstLaunch() && !model.beginFirstLaunch())
        #expect(NotchPeek(model: model).offerPlayback)
        var opened = 0
        model.onSetup = { opened += 1 }
        model.requestPlayback()
        #expect(opened == 1 && !model.showMusic && !model.showAnySound)
        #expect(!fixture.music.observing && fixture.input.starts == 0)
        model.turnOnPlayback()
        model.turnOnPlayback()
        #expect(!model.offersPlayback)
        #expect(model.showMusic && model.showMusicWave && model.showAnySound && model.chromeWaveEnabled)
        #expect(model.showNowPlaying && !model.offersNowPlaying)
        #expect(fixture.music.observing && fixture.input.starts == 1)
        let restored = HubModel(defaults: fixture.defaults)
        defer { restored.stop() }
        #expect(!restored.beginFirstLaunch() && !restored.offersPlayback)
        #expect(restored.showMusic && restored.showMusicWave && restored.showAnySound && restored.chromeWaveEnabled)
        #expect(restored.showNowPlaying && !restored.offersNowPlaying)
        model.toggleMusicWave()
        #expect(!model.showMusicWave && model.showMusic && model.showAnySound)
        model.toggleMusic()
        #expect(model.showAnySound && !model.offersPlayback)
        model.toggleAnySound()
        #expect(!model.showAnySound && model.offersPlayback && fixture.input.closes == 1)
    }

    @Test func notNowSurvivesRelaunchWhileIndividualSwitchesStillWork() throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.declinePlayback()
        #expect(!NotchPeek(model: model).offerPlayback)
        #expect(!fixture.music.observing && fixture.input.starts == 0)
        let next = HubModel(defaults: fixture.defaults, musicMonitor: fixture.music)
        defer { next.stop() }
        #expect(!next.offersPlayback)
        next.onSetup = { Issue.record("Declined offer appeared again") }
        next.requestPlayback()
        next.toggleMusic()
        #expect(next.showMusic && !next.showMusicWave && !next.showAnySound)
        next.toggleMusicWave()
        #expect(next.showMusicWave && !next.showAnySound)
        next.toggleMusic()
        #expect(!NotchPeek(model: next).offerPlayback)
    }

    @Test func jobsKeepTheirActionsAndAStaleOfferDoesNothing() throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        #expect(NotchPeek(model: model).offerPlayback)
        model.startStopwatch()
        #expect(!NotchPeek(model: model).offerPlayback)
        model.toggleMusic()
        model.onSetup = { Issue.record("Stale offer") }
        model.requestPlayback()
        #expect(!model.showMusicWave && !model.showAnySound && !model.offersPlayback)
    }

    @Test func distinctRecoveryLinksAndNoUnpromptedRetry() throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.toggleMusic()
        model.confirmMusicWave()
        #expect(model.playbackHelp.isEmpty)
        fixture.music.onDenied?(.spotify)
        model.updateAudioAccess(.denied)
        #expect(NotchPeek(model: model).playbackHelp == [.spotifyDenied, .audioDenied])
        model.updateAudioAccess(.noEvidence)
        #expect(model.playbackHelp.contains(.audioDenied))
        var urls: [URL] = []
        var retries = 0
        model.leftPrivacySettings { retries += 1 }
        #expect(retries == 0)
        model.openPlaybackSettings(.spotifyDenied) { urls.append($0); return true }
        model.leftPrivacySettings { retries += 1 }
        #expect(retries == 0)
        let failed = model.openPlaybackSettings(.audioDenied) { _ in false }
        #expect(!failed && model.notice?.contains("Screen & System Audio Recording") == true)
        model.leftPrivacySettings { retries += 1 }
        #expect(retries == 0)
        model.openPlaybackSettings(.audioDenied) { urls.append($0); return true }
        model.leftPrivacySettings { retries += 1 }
        model.leftPrivacySettings { retries += 1 }
        #expect(retries == 1)
        #expect(urls.map(\.scheme) == ["x-apple.systempreferences", "x-apple.systempreferences"])
        // macOS 15 finds no query in an address like this, but still opens it.
        #expect(urls.first?.absoluteString.hasSuffix("?Privacy_Automation") == true)
        if #available(macOS 26, *) { #expect(urls.last?.absoluteString.hasSuffix("?Privacy_AudioCapture") == true) }
        else { #expect(urls.last?.absoluteString.hasSuffix("?Privacy_ScreenCapture") == true) }
        #expect(model.playbackHelp == [.spotifyDenied])
        fixture.music.onAccessRestored?(.spotify)
        #expect(model.playbackHelp.isEmpty && model.musicPermissionHelp == nil)
        model.openPlaybackSettings(.audioDenied) { _ in Issue.record("Stale settings action"); return true }
        model.setSong(MusicTrack(source: .spotify, title: "Test", artist: "", isPlaying: true, canControl: true))
        model.updateAudioAccess(.unverified)
        #expect(model.playbackHelp == [.checkAudio])
        model.setSong(nil)
        #expect(model.playbackHelp == [.checkAudio])
        model.updateAudioAccess(.denied)
        model.toggleMusicWave()
        #expect(model.playbackHelp.isEmpty)
    }

    @Test func twoSilentSourcesKeepOneMessageUntilRealSignal() throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.toggleAnySound()
        let time = ContinuousClock.now
        func play(_ id: UInt32, initial: [PlaybackHelp], silent: [PlaybackHelp], thenSignal: Bool = false) {
            let app = SoundApp(key: "app-\(id)", name: "App", path: "", pid: 22)
            let group = SoundGroup(app: app, clients: [SoundClient(app: app, object: id, pid: 22, route: 1)])
            var tap = WaveSilence()
            func sample(zero: Bool, at offset: Duration) {
                let levels = tap.display([0, 0, 0, 0, 0], exactZero: zero, now: time + offset)
                model.soundMonitor.accept([SoundReading(group: group, windows: 1, levels: levels, access: tap.access)])
            }
            fixture.input.snapshot?(group.clients)
            sample(zero: true, at: .zero)
            #expect(model.playbackHelp == initial)
            sample(zero: true, at: .seconds(3))
            #expect(model.playbackHelp == silent)
            if thenSignal {
                sample(zero: false, at: .seconds(4))
                #expect(model.playbackHelp.isEmpty)
            }
            fixture.input.snapshot?([])
            #expect(model.playbackHelp == (thenSignal ? [] : silent))
        }
        play(1, initial: [], silent: [.checkAudio])
        play(2, initial: [.checkAudio], silent: [.checkAudio], thenSignal: true)
        play(3, initial: [], silent: [])
    }

    @Test func signalIsSharedAcrossModesButNeverSavedOrKeptAfterRefusal() throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.toggleMusic()
        model.confirmMusicWave()
        model.updateAudioAccess(.receiving)
        model.toggleAnySound()
        model.soundMonitor.accessChanged?(.unverified)
        #expect(model.playbackHelp.isEmpty)
        let restored = HubModel(defaults: fixture.defaults)
        defer { restored.stop() }
        restored.updateAudioAccess(.unverified)
        #expect(restored.playbackHelp == [.checkAudio])
        model.soundMonitor.accessChanged?(.denied)
        model.soundMonitor.accessChanged?(.noEvidence)
        model.soundMonitor.accessChanged?(.unverified)
        #expect(model.playbackHelp == [.audioDenied])
        model.toggleAnySound()
        model.toggleMusicWave()
        model.confirmMusicWave()
        model.updateAudioAccess(.unverified)
        #expect(model.playbackHelp == [.checkAudio])
    }

    @Test func returningFromAudioSettingsWhileIdleLetsNextSourceDecide() throws {
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.toggleAnySound()
        for issue in [PlaybackHelp.audioDenied, .checkAudio] {
            model.soundMonitor.accessChanged?(issue == .audioDenied ? .denied : .unverified)
            #expect(model.playbackHelp == [issue])
            #expect(model.openPlaybackSettings(issue) { _ in true })
            model.leftPrivacySettings { Issue.record("Unexpected music-only retry") }
            #expect(model.playbackHelp.isEmpty && fixture.input.replacements.isEmpty)
            model.soundMonitor.accessChanged?(.noEvidence)
            #expect(model.playbackHelp.isEmpty)
        }
        model.soundMonitor.accessChanged?(.denied)
        model.leftPrivacySettings { Issue.record("Repeated retry") }
        #expect(model.playbackHelp == [.audioDenied])
    }

    @Test func turnOnClickOpensSetupOnceWithoutOpeningDetails() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { true }, trackMouse: false)
        defer { presenter.refresh(summary: Summary(model), visible: false, screens: []) }
        var prompts = 0
        model.onSetup = { prompts += 1 }
        presenter.onClick = { _, _ in Issue.record("The button should not open job details") }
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
        host.rootView.onPlayback()
        host.mouseMoved(with: try event(.mouseMoved, CGPoint(x: camera.midX, y: camera.midY)))
        let end = ContinuousClock.now + .seconds(2)
        while !content.settled && .now < end { try await Task.sleep(for: .milliseconds(10)) }
        let peek = try #require(content.peek)
        try #require(content.settled && peek.offerPlayback && prompts == 0)
        let point = CGPoint(x: camera.midX + placement.platformWidth / 2 - 80,
                            y: camera.minY - NotchPeek.top - peek.cardHeight / 2)
        host.mouseMoved(with: try event(.mouseMoved, point))
        panel.sendEvent(try event(.leftMouseDown, point))
        panel.sendEvent(try event(.leftMouseUp, point))
        await Task.yield()
        #expect(prompts == 1 && content.peek == nil)
        #expect(!fixture.music.observing && fixture.input.starts == 0)
    }

    #if DEBUG
    @Test func endingTheTrackKeepsTheHelpSurfaceUntilThePointerLeaves() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.toggleMusic()
        model.confirmMusicWave()
        model.setSong(MusicTrack(source: .spotify, title: "Northbound", artist: "Elm Court",
                                 isPlaying: true, canControl: false))
        model.updateAudioAccess(.unverified)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { true }, trackMouse: false)
        presenter.playerPID = { _ in nil }
        defer { presenter.refresh(summary: Summary(model), visible: false, screens: []) }
        func refresh() { presenter.refresh(summary: Summary(model), visible: true, screens: [screen]) }
        refresh()
        let panel = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(panel.contentView as? NotchHostingView)
        let content = host.rootView.content
        func expectHeight(_ height: CGFloat, preview: String) async throws {
            for _ in 0..<120 where !content.settled { try await Task.sleep(for: .milliseconds(10)) }
            try #require(content.settled && content.peek?.height == height)
            let camera = try #require(content.placement?.frame)
            #expect(host.presentedPath?.boundingBoxOfPath.height == camera.height + height)
            let peek = try #require(content.peek)
            try PeekCardRenderTests().render(peek, summary: Summary(model), dark: true,
                                             name: preview, outputKey: "ARRIVE_Q13C_RENDERS")
        }
        presenter.setPreviewOpen(true)
        try await expectHeight(96, preview: "silent-player")
        model.setSong(nil)
        refresh()
        #expect(content.settled && content.peek?.height == 96 && content.peek?.player == nil)
        presenter.resetPeek()
        presenter.setPreviewOpen(true)
        try await expectHeight(94, preview: "between-sounds")
        #expect(content.peek?.helpOnly == true && content.peek?.playbackHelp == [.checkAudio])
    }
    #endif

    @Test func disclosureSaysWhatIsHeardAndNotKept() {
        for phrase in ["every app", "calls", "videos", "loudness only", "saves nothing"] {
            #expect(PlaybackSetup.disclosure.contains(phrase))
        }
        // The window itself says it too, not only its tooltip.
        guard #available(macOS 14.2, *) else { return }
        for phrase in ["every app", "loudness", "saves nothing", "macOS will ask"] {
            #expect(SetupView.musicQuestions.contains(phrase))
        }
    }

    @Test func renderEmptyHoverAndBothRecoveryActionsWithAndWithoutJobs() throws {
        _ = NSApplication.shared
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        func render(_ name: String) throws {
            try PeekCardRenderTests().render(NotchPeek(model: model), summary: Summary(model),
                dark: true, name: name, outputKey: "ARRIVE_Q13C_RENDERS")
        }
        try render("empty")
        model.toggleMusic()
        model.confirmMusicWave()
        model.updateAudioAccess(.denied)
        #expect(NotchPeek(model: model).helpOnly)
        try render("audio")
        fixture.music.onDenied?(.spotify)
        try render("both")
        model.setSong(MusicTrack(source: .spotify, title: "Northbound", artist: "Elm Court",
                                 isPlaying: true, canControl: false))
        try render("player")
        for i in 0..<4 {
            let now = Date()
            let job = Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                               title: "Export \(i + 1)", state: .running, startedAt: now, updatedAt: now)
            try model.accept(job)
        }
        let wait = NotchPeek(model: model)
        #expect(wait.canWait && wait.rows.count == 2 && wait.more == 2)
        #expect(!wait.offerPlayback && wait.height <= NotchPeek.maximumHeight)
        try render("jobs")
    }

    @Test func sharedAudioAndSpotifyDenialsNeverHideTheTitle() throws {
        guard #available(macOS 14.2, *) else { return }
        let fixture = try SetupFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.turnOnPlayback()
        let track = MusicTrack(source: .spotify, title: "Northbound", artist: "Elm Court",
                               isPlaying: true, canControl: false)
        model.setSong(track)
        fixture.music.onDenied?(.spotify)
        model.soundMonitor.accessChanged?(.denied)
        let peek = NotchPeek(model: model)
        #expect(peek.player?.song == track && peek.playbackHelp == [.spotifyDenied, .audioDenied])
        model.toggleMusic()
        #expect(model.playbackHelp == [.audioDenied])
        model.toggleAnySound()
        model.soundMonitor.accessChanged?(.denied)
        #expect(model.playbackHelp.isEmpty)
    }
}
