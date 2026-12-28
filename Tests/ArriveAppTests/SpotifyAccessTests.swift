import AppKit
import Testing
import os
@testable import Arrive

@MainActor struct SpotifyAccessTests {
    private enum Call: Sendable, Equatable {
        case prompt(MusicSource, pid_t), silent(MusicSource, pid_t), event(MusicCommand?, pid_t)
    }

    private let calls = OSAllocatedUnfairLock(initialState: [Call]())
    private let song = MusicTrack(source: .spotify, title: "Northbound", artist: "Elm Court",
                                  isPlaying: true, canControl: true)

    private func eventually(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func deniedPlayerStaysReadOnlyUntilOneSilentRecheckSucceeds() async throws {
        let monitor = MusicMonitor(running: { $0 == .spotify ? 31 : nil }, authorize: { [calls] source, pid in
            calls.withLock { $0.append(.prompt(source, pid)) }
            throw PlayerEvents.Failure(status: Int(errAEEventNotPermitted))
        }, recheck: { [calls] source, pid in
            #expect(!Thread.isMainThread)
            calls.withLock { $0.append(.silent(source, pid)) }
        }, send: { [calls, song] command, _, pid in
            calls.withLock { $0.append(.event(command, pid)) }
            return song
        })
        var denied = [MusicSource]()
        var restored = [MusicSource]()
        monitor.onDenied = { denied.append($0) }
        monitor.onAccessRestored = { restored.append($0) }
        monitor.start()
        defer { monitor.stop() }
        try await eventually { denied == [.spotify] }
        monitor.receive(.spotify, fields: ["Player State": "Playing", "Name": "Earlier"])
        monitor.control(.next)
        monitor.reconcile()
        #expect(monitor.current?.title == "Earlier" && monitor.current?.canControl == false)
        #expect(calls.withLock { $0 } == [.prompt(.spotify, 31)])

        monitor.recheckDeniedAccess()
        monitor.recheckDeniedAccess()
        try await eventually { monitor.current == song }
        monitor.recheckDeniedAccess()
        #expect(restored == [.spotify] && denied == [.spotify])
        #expect(calls.withLock { $0 } == [.prompt(.spotify, 31), .silent(.spotify, 31), .event(nil, 31)])
    }

    @Test(arguments: [Int(errAEEventWouldRequireUserConsent), Int(errAETimeout), Int(procNotFound)])
    func unresolvedConsentAndTransportFailuresDoNotReportDenial(status: Int) async throws {
        let monitor = MusicMonitor(running: { $0 == .spotify ? 31 : nil }, send: { [song] command, _, _ in
            if command != nil { throw PlayerEvents.Failure(status: status) }
            return song
        })
        var denied = [MusicSource]()
        monitor.onDenied = { denied.append($0) }
        monitor.start()
        defer { monitor.stop() }
        try await eventually { monitor.current == song }
        monitor.control(.next)
        try await eventually { monitor.current?.canControl == false }
        #expect(denied.isEmpty)
    }

    @Test func revocationAndRelaunchNeverReplayCommandsOrPromptAgain() async throws {
        var spotify: pid_t? = 31
        let monitor = MusicMonitor(running: { $0 == .spotify ? spotify : nil }, authorize: { [calls] source, pid in
            calls.withLock { $0.append(.prompt(source, pid)) }
        }, recheck: { [calls] source, pid in
            calls.withLock { $0.append(.silent(source, pid)) }
            if pid == 31 { throw PlayerEvents.Failure.denied }
        }, send: { [calls, song] command, _, pid in
            calls.withLock { $0.append(.event(command, pid)) }
            if command != nil { throw PlayerEvents.Failure.denied }
            return song
        })
        var denied = [MusicSource]()
        var restored = [MusicSource]()
        monitor.onDenied = { denied.append($0) }
        monitor.onAccessRestored = { restored.append($0) }
        monitor.start()
        defer { monitor.stop() }
        try await eventually { monitor.current == song }
        monitor.control(.playPause)
        monitor.control(.next)
        try await eventually { denied == [.spotify] }
        monitor.recheckDeniedAccess()
        try await eventually { calls.withLock { $0.last == .silent(.spotify, 31) } }
        #expect(monitor.current?.canControl == false && restored.isEmpty)
        spotify = nil
        monitor.recheckDeniedAccess()
        #expect(monitor.current == nil)
        spotify = 32
        monitor.reconcile()
        try await eventually { monitor.current == song }
        #expect(denied == [.spotify] && restored == [.spotify])
        #expect(calls.withLock { $0 } == [
            .prompt(.spotify, 31), .event(nil, 31), .event(.playPause, 31),
            .silent(.spotify, 31), .silent(.spotify, 32), .event(nil, 32)
        ])
    }
}
