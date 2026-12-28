import AppKit
import Testing
@testable import Arrive

private final class MusicCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [MusicCommand?] = []
    private var main = false

    func record(_ command: MusicCommand?) {
        lock.withLock {
            calls.append(command)
            main = main || Thread.isMainThread
        }
    }
    var commands: [MusicCommand?] { lock.withLock { calls } }
    var usedMain: Bool { lock.withLock { main } }
}

@Suite(.serialized)
@MainActor struct MusicMonitorTests {
    private let playing = ["Player State": "Playing", "Name": "Northbound", "Artist": "Elm Court"]

    private func eventually(_ test: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !test(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(test())
    }

    @Test func disabledAndQuitPlayersReceiveNothing() async throws {
        let suite = "ArriveMusic-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let calls = MusicCalls()
        let monitor = MusicMonitor(running: { _ in nil }, observeSystem: true,
                                   authorize: { _, _ in calls.record(nil) },
                                   send: { command, _, _ in calls.record(command); return nil })
        let model = HubModel(defaults: defaults, musicMonitor: monitor)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        model.startMusicIfEnabled()
        #expect(!model.showMusic && !monitor.observing)
        model.toggleMusic()
        #expect(monitor.observing && defaults.bool(forKey: "showMusic"))
        monitor.receive(.spotify, fields: playing)
        monitor.control(.playPause)
        model.toggleMusic()
        monitor.receive(.appleMusic, fields: playing)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!monitor.observing && model.song == nil)
        #expect(calls.commands.isEmpty)
    }

    @Test func liveDiscoveryDoesNotOpenQuitPlayers() async throws {
        guard MusicSource.native.allSatisfy({ $0.runningPID == nil }) else { return }
        // Use actual observers and discovery. If a player launches during
        // this check the injected transports still cannot request access.
        let calls = MusicCalls()
        let monitor = MusicMonitor(running: { $0.runningPID }, observeSystem: true,
                                   authorize: { _, _ in calls.record(nil) },
                                   send: { command, _, _ in calls.record(command); return nil })
        monitor.start()
        defer { monitor.stop() }
        try await Task.sleep(for: .milliseconds(180))
        #expect(calls.commands.isEmpty && monitor.current == nil)
        #expect(MusicSource.native.allSatisfy { $0.runningPID == nil })
    }

    @Test func slowDenialIsReadOnlyAndDoesNotAffectJobs() async throws {
        let suite = "ArriveMusic-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let calls = MusicCalls()
        let monitor = MusicMonitor(running: { $0 == .appleMusic ? 31 : nil }, timeout: .milliseconds(15),
                                   authorize: { _, _ in
            Thread.sleep(forTimeInterval: 0.08)
            throw PlayerEvents.Failure.denied
        }, send: { command, _, _ in calls.record(command); return nil })
        let model = HubModel(defaults: defaults, musicMonitor: monitor)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        var alerts = 0
        model.onEvent = { _ in alerts += 1 }
        model.onAlert = { _ in alerts += 1 }
        model.toggleMusic()
        monitor.receive(.appleMusic, fields: playing)
        try await eventually { model.musicPermissionHelp?.contains("Automation") == true }
        #expect(model.song?.canControl == false)
        #expect(model.song?.title == "Northbound")
        #expect(alerts == 0 && model.visible.isEmpty && model.store.group == nil)
        model.dismissMusicHelp()
        model.musicCommand(.next)
        monitor.receive(.appleMusic, fields: playing)
        #expect(model.musicPermissionHelp == nil && calls.commands.isEmpty)
        #expect(defaults.persistentDomain(forName: suite)?.description.contains("Northbound") != true)
        model.startStopwatch()
        #expect(model.stopwatch != nil)
        model.toggleMusic()
        #expect(model.song == nil && !monitor.observing)
    }

    @Test func optionalFieldsSwitchingAndPauseDeadline() {
        var date = ContinuousClock.now
        let monitor = MusicMonitor(running: { $0 == .appleMusic ? 31 : 32 }, now: { date },
                                   send: { _, _, _ in throw PlayerEvents.Failure.denied })
        monitor.start()
        defer { monitor.stop() }
        monitor.receive(.spotify, fields: ["Player State": 1, "Name": "Ignored"])
        monitor.receive(.appleMusic, fields: ["Player State": "Unknown"])
        #expect(monitor.current == nil)
        monitor.receive(.spotify, fields: ["Player State": "Playing", "Artist": 42])
        #expect(monitor.current?.title == "Spotify")
        date += .seconds(2)
        monitor.receive(.appleMusic, fields: playing)
        #expect(monitor.current?.source == .spotify)
        date += .seconds(1)
        monitor.reconcile()
        #expect(monitor.current?.source == .appleMusic)
        monitor.receive(.spotify, fields: ["Player State": "Playing", "Name": "One\nTwo"])
        #expect(monitor.current?.source == .appleMusic)
        monitor.receive(.appleMusic, fields: ["Player State": "Stopped"])
        #expect(monitor.current?.title == "One Two")
        monitor.receive(.spotify, fields: ["Player State": "Paused"])
        date += .seconds(299)
        monitor.receive(.spotify, fields: ["Player State": "Paused"])
        #expect(monitor.current?.isPlaying == false)
        date += .seconds(1)
        monitor.reconcile()
        #expect(monitor.current == nil)
        monitor.receive(.spotify, fields: ["Player State": "Paused", "Name": "Refreshed"])
        #expect(monitor.current == nil)
        monitor.receive(.spotify, fields: playing)
        #expect(monitor.current?.isPlaying == true)
    }

    @Test func rapidNextPressesAreSerialized() async throws {
        let calls = MusicCalls()
        let monitor = MusicMonitor(running: { $0 == .spotify ? 31 : nil }, send: { command, player, _ in
            calls.record(command)
            if command != nil { return nil }
            return MusicTrack(source: player, title: "Northbound", artist: "", isPlaying: true, canControl: true)
        })
        monitor.start()
        defer { monitor.stop() }
        try await eventually { monitor.current?.canControl == true }
        monitor.control(.next)
        monitor.control(.next)
        try await eventually { calls.commands.count == 5 }
        #expect(calls.commands == [nil, .next, nil, .next, nil])
    }

    @Test(arguments: MusicSource.native)
    func commandsAreOffMainAndRequireCurrentProcess(source: MusicSource) async throws {
        let calls = MusicCalls()
        var pid: pid_t? = 31
        let monitor = MusicMonitor(running: { $0 == source ? pid : nil }, send: { command, player, _ in
            calls.record(command)
            return MusicTrack(source: player, title: "Northbound", artist: "", isPlaying: true, canControl: true)
        })
        monitor.start()
        defer { monitor.stop() }
        try await eventually { monitor.current?.canControl == true }
        for (index, command) in [MusicCommand.previous, .playPause, .next].enumerated() {
            monitor.control(command)
            try await eventually { calls.commands.count == index + 2 }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }
        pid = nil
        monitor.control(.playPause)
        #expect(monitor.current == nil)
        #expect(!calls.usedMain)
        #expect(calls.commands == [nil, .previous, .playPause, .next])
    }

    @Test func timeoutAndOldRepliesCannotOverwriteNewerNotifications() async throws {
        let calls = MusicCalls()
        var pid: pid_t? = 41
        let monitor = MusicMonitor(running: { $0 == .spotify ? pid : nil }, timeout: .milliseconds(30),
                                   send: { command, player, process in
            calls.record(command)
            if process == 41 { Thread.sleep(forTimeInterval: 0.18) }
            return MusicTrack(source: player, title: process == 41 ? "Late" : "New", artist: "",
                              isPlaying: true, canControl: true)
        })
        monitor.start()
        defer { monitor.stop() }
        try await eventually { !calls.commands.isEmpty }
        monitor.receive(.spotify, fields: playing)
        try await Task.sleep(for: .milliseconds(60))
        #expect(monitor.current?.title == "Northbound" && monitor.current?.canControl == false)
        pid = 42
        monitor.reconcile()
        try await eventually { monitor.current?.title == "New" }
        try await Task.sleep(for: .milliseconds(160))
        #expect(monitor.current?.title == "New" && monitor.current?.canControl == true)
        monitor.stop()
        monitor.receive(.spotify, fields: playing)
        #expect(!monitor.observing && monitor.current == nil)
    }
}
