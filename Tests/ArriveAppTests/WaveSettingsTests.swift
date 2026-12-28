import AppKit
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct WaveSettingsTests {
    private func fakeMonitor() -> MusicMonitor {
        MusicMonitor(running: { _ in nil }, send: { _, _, _ in
            Issue.record("The settings must not send player commands.")
            return nil
        })
    }

    @Test func optInPersistsAndBothSwitchesStopTheWaveImmediately() throws {
        let suite = "ArriveWave-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = fakeMonitor()
        let model = HubModel(defaults: defaults, musicMonitor: monitor)
        defer { model.stop() }
        var changes: [Bool] = []
        model.onChange = { [weak model] in changes.append(model?.showMusicWave == true) }
        #expect(!model.showMusicWave)
        model.toggleMusicWave()
        #expect(!model.showMusicWave && changes.isEmpty)
        model.toggleMusic()
        #expect(!model.showMusicWave && monitor.observing)
        model.toggleMusicWave()
        #expect(model.chromeWaveEnabled)
        #expect(changes == [true])
        let relaunched = HubModel(defaults: defaults, musicMonitor: fakeMonitor())
        defer { relaunched.stop() }
        #expect(relaunched.showMusic && relaunched.showMusicWave && relaunched.chromeWaveEnabled)

        model.toggleMusicWave()
        #expect(changes == [true, false])
        #expect(monitor.observing && !defaults.bool(forKey: "showMusicWave") && !model.chromeWaveEnabled)
        model.toggleMusicWave()
        model.toggleMusic()
        #expect(changes == [true, false, true, false])
        #expect(!monitor.observing && !model.showMusicWave)
        #expect(!model.chromeWaveEnabled && !defaults.bool(forKey: "chromeWaveEnabled"))
        #expect(!defaults.bool(forKey: "showMusicWave"))
        model.toggleMusic()
        #expect(!model.showMusicWave)
    }

    @Test func bothSwitchesReachTheMusicViewBeforeItRedraws() throws {
        let suite = "ArriveWave-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = HubModel(defaults: defaults, musicMonitor: fakeMonitor())
        defer { model.stop() }
        model.toggleMusic()
        model.setSong(MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window",
                                 isPlaying: true, canControl: true))
        #expect(model.player?.wave == false)
        var shown = [Bool?]()
        model.onChange = { [weak model] in shown.append(model?.player?.wave) }
        model.toggleMusicWave()
        model.toggleMusicWave()
        model.confirmMusicWave()
        #expect(shown == [true, false, true])
        // Between two songs the last one is still on screen.
        model.setSong(nil)
        #expect(model.player?.held == true)
        model.toggleMusicWave()
        model.toggleMusicWave()
        #expect(shown == [true, false, true, false, true] && model.player?.held == true)
        // With music off there is no player left to draw.
        model.toggleMusic()
        #expect(shown.count == 6 && shown.last == .some(nil) && model.player == nil)
    }

    @Test func staleWavePreferenceCannotOptInWhenMusicReturns() throws {
        let suite = "ArriveWave-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "showMusicWave")
        let model = HubModel(defaults: defaults, musicMonitor: fakeMonitor())
        defer { model.stop() }
        #expect(!model.showMusicWave)
        model.toggleMusic()
        #expect(!model.showMusicWave && !defaults.bool(forKey: "showMusicWave"))
    }

    @Test func disclosureFitsBeforeOptIn() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let host = NSHostingView(rootView: MusicWaveSheet {
                Issue.record("Opening the disclosure must not enable audio.")
            }
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let size = host.fittingSize
            #expect(size.width == 360 && size.height > 100 && size.height <= 400)
            guard let path = ProcessInfo.processInfo.environment["ARRIVE_WAVE_SHOTS"] else { continue }
            try #require(path.hasPrefix("/"))
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let panel = FloatingPanel(shadow: false)
            panel.appearance = host.appearance
            panel.setContentSize(size)
            panel.contentView = host
            defer { panel.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            let file = dark ? "wave-disclosure-dark.png" : "wave-disclosure-light.png"
            try png.write(to: url.appendingPathComponent(file), options: .withoutOverwriting)
        }
    }
}
