import ArriveIPC
import Foundation
import Testing
@testable import Arrive

@MainActor
struct BrowserLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_LIVE_SITE"] != nil))
    func playPauseInChrome() async throws {
        let env = ProcessInfo.processInfo.environment
        let site = try #require(MediaSite(rawValue: env["ARRIVE_LIVE_SITE"] ?? ""))
        let long = env["ARRIVE_LONG_PAUSE"] == "1"
        let background = long || env["ARRIVE_HIDDEN_TAB"] == "1"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fm = FileManager.default
        let work = URL(fileURLWithPath: "/private/tmp/arrive-live-" + UUID().uuidString.prefix(8))
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let paths = try HubPaths(directory: work.appendingPathComponent("hub"))
        let monitor = MusicMonitor(running: { _ in nil }, browser: BrowserMedia(), send: { _, _, _ in nil })
        var previousState: Bool?
        monitor.onChange = { current in
            if current?.isPlaying != previousState {
                print("Observed", current.map { $0.isPlaying ? "playing" : "paused" } ?? "cleared")
                previousState = current?.isPlaying
            }
        }
        monitor.start(paths: paths)
        defer { monitor.stop() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", root.appendingPathComponent("Tests/Chrome/live_media.py").path, work.path, site.rawValue]
        try process.run()
        defer {
            try? Data().write(to: work.appendingPathComponent("stop"))
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        func windowReady() -> Bool {
            if !background {
                return fm.fileExists(atPath: work.appendingPathComponent("reports/playing.txt").path)
            }
            return fm.fileExists(atPath: work.appendingPathComponent("reports/hidden.txt").path) &&
            !fm.fileExists(atPath: work.appendingPathComponent("reports/visible-again.txt").path)
        }
        func waitForPlayback(_ expected: Bool, seconds: Int) async throws -> BrowserTrack {
            let until = ContinuousClock.now + .seconds(seconds)
            while process.isRunning && ContinuousClock.now < until {
                if let track = monitor.current?.browser, track.isPlaying == expected,
                   track.site == site, track.canControl, track.title != nil, track.artist != nil, windowReady() {
                    return track
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            print("Timed out awaiting", expected ? "playback" : "pause", "with expected visibility", windowReady())
            throw HubError.timeout
        }
        var playing = try await waitForPlayback(true, seconds: 110)
        print("Playback monitor received title, artist and pause. Hidden tab required", background)
        if env["ARRIVE_TEST_SEEK_NEXT"] == "1" {
            try #require(!background, "Seek and Next require the foreground check")
            playing = try await checkContinuity(monitor, initial: playing, work: work, process: process)
        }
        if long { try await Task.sleep(for: .seconds(70)) }
        guard monitor.current?.browser?.id == playing.id, windowReady() else { throw HubError.disconnected }
        monitor.control(.playPause)
        let paused = try await waitForPlayback(false, seconds: 6)
        guard playing.connection == paused.connection, playing.id == paused.id else { throw HubError.invalidFrame }
        let until = ContinuousClock.now + .seconds(long ? 240 : 6)
        while ContinuousClock.now < until {
            guard let track = monitor.current?.browser, !track.isPlaying,
                  track.id == paused.id, track.connection == paused.connection,
                  windowReady(), process.isRunning else {
                print("Paused observation lost", monitor.current == nil, "window ready", windowReady())
                throw HubError.disconnected
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let renewed = monitor.current?.browser?.seq ?? 0
        #expect(renewed > paused.seq)
        monitor.control(.playPause)
        let resumed = try await waitForPlayback(true, seconds: 8)
        guard resumed.connection == paused.connection, resumed.id == paused.id, resumed.seq > renewed,
              resumed.title == playing.title, resumed.artist == playing.artist else { throw HubError.invalidFrame }
        print("Confirmed pause, fresh observations and matching resumed track. Pause seconds", long ? 240 : 6)
        try Data().write(to: work.appendingPathComponent("stop"))
        let untilExit = ContinuousClock.now + .seconds(5)
        while monitor.current != nil && ContinuousClock.now < untilExit {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(monitor.current == nil)
    }

    private func checkContinuity(_ monitor: MusicMonitor, initial: BrowserTrack,
                                 work: URL, process: Process) async throws -> BrowserTrack {
        func reported(_ step: String) -> Bool {
            FileManager.default.fileExists(atPath: work.appendingPathComponent("reports/\(step).txt").path)
        }
        try #require(!reported("seek-start"), "The Mac must observe playback before the seek")
        // Check every publication to catch a clear and reappearance within one polling interval.
        let previous = monitor.onChange
        defer { monitor.onChange = previous }
        var interrupted = false
        monitor.onChange = { current in
            previous?(current)
            guard let track = current?.browser, track.isPlaying, track.connection == initial.connection,
                  track.site == initial.site else { interrupted = true; return }
            // Each new ID reconstructs the start from a relative age sent over IPC.
            let drift = initial.since.duration(to: track.since)
            if drift < .milliseconds(-500) || drift > .milliseconds(500) {
                print("Playback start drift", drift)
                interrupted = true
            }
        }
        let deadline = ContinuousClock.now + .seconds(35)
        var sequenceAtSeek: Int?
        var afterSeek: BrowserTrack?
        while process.isRunning && ContinuousClock.now < deadline {
            for marker in ["unstable-start", "ad-between", "seek-failed", "no-next", "next-failed", "fixture-error"]
                where reported(marker) {
                print("Seek and Next fixture stopped", marker)
                throw HubError.invalidFrame
            }
            guard !interrupted, let track = monitor.current?.browser else {
                print("Lost continuous playing state, connection or start time")
                throw HubError.disconnected
            }
            if reported("seeked"), !reported("next-start") {
                if let seq = sequenceAtSeek, track.seq > seq, track.title == initial.title,
                   track.artist == initial.artist {
                    afterSeek = track
                } else if sequenceAtSeek == nil {
                    sequenceAtSeek = track.seq
                }
            }
            if let afterSeek, reported("next-playing"), track.canControl, track.seq > afterSeek.seq,
               track.id != afterSeek.id, track.title != nil, track.title != initial.title, track.artist != nil {
                print("Confirmed 60-second seek and Next on one continuous connection with original playback age")
                return track
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("Seek and Next timed out. Post-seek heartbeat", afterSeek != nil, "next playing", reported("next-playing"))
        throw HubError.timeout
    }
}
