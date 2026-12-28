import ArriveIPC
import Foundation
import Testing
@testable import Arrive

struct BrowserMediaTests {
    let start = ContinuousClock.now
    let a = UUID(), b = UUID()
    let first = String(repeating: "a", count: 32)
    let second = String(repeating: "b", count: 32)

    func observation(_ seq: Int, _ age: Int, paused: Bool = false, alternate: Bool = false,
                     readOnly: Bool = false) -> MediaFrame {
        .snapshot(MediaSnapshot(id: alternate ? second : first, seq: seq, site: alternate ? .youtubeMusic : .youtube,
            state: paused ? .paused : .playing, ageMs: age, title: "Sample", artist: "Example",
            controls: readOnly ? [] : [paused ? .play : .pause]))
    }

    @Test func ageFreshnessTiesAndFallbackAcrossWorkers() {
        var state = BrowserSelection()
        state.receive(observation(1, 999), from: a, at: start)
        #expect(state.current == nil)
        state.receive(observation(2, 1000), from: a, at: start)
        state.receive(observation(1, 1000, alternate: true), from: b, at: start)
        #expect(state.current?.connection == a)
        state.receive(observation(3, 1000), from: a, at: start + .seconds(2))
        #expect(state.current?.since == start - .seconds(1))
        state.receive(observation(2, 2500, alternate: true), from: b, at: start + .seconds(3))
        // A heartbeat cannot jump ahead. A distinct playing interval can.
        #expect(state.current?.connection == a)
        state.receive(.clear(id: second, seq: 3), from: b, at: start + .seconds(3))
        state.receive(observation(4, 1500), from: b, at: start + .seconds(3))
        #expect(state.current?.connection == b)
        state.receive(nil, from: b, at: start + .seconds(3))
        #expect(state.current?.connection == a)
        state.receive(observation(3, 1000), from: a, at: start + .seconds(5))
        state.expire(at: start + .seconds(6))
        #expect(state.current == nil)
        #expect(state.deadline == nil)
    }

    @Test func duplicatePauseDoesNotExtendFiveMinutesOrOutrankPlayback() {
        var state = BrowserSelection()
        state.receive(observation(1, 298000, paused: true), from: a, at: start)
        state.receive(observation(2, 0, paused: true), from: a, at: start + .seconds(1))
        #expect(state.deadline == start + .seconds(2))
        state.receive(observation(1, 400000, alternate: true), from: b, at: start + .seconds(1))
        #expect(state.current?.connection == b)
        state.receive(nil, from: b, at: start + .seconds(2))
        #expect(state.current == nil)
        state.receive(observation(3, 0, paused: true), from: a, at: start + .seconds(3))
        #expect(state.current == nil)
        state.receive(observation(3, 300000, paused: true), from: b, at: start + .seconds(3))
        #expect(state.current == nil)
    }

    @Test func commandsAreBoundToCurrentWorkerRouteAndSequence() throws {
        var state = BrowserSelection()
        state.receive(observation(1, 3000), from: a, at: start)
        let old = try #require(state.current)
        let sent = state.command(for: old, at: start)
        let request = try #require(sent)
        #expect(request.action == .pause)
        #expect(state.command(for: old, at: start) == nil)
        state.receive(.result(.init(id: first, seq: 1, request: 2, status: .ok)), from: a, at: start)
        #expect(state.command(for: old, at: start) == nil)
        state.receive(.result(.init(id: first, seq: 1, request: 1, status: .ok)), from: a, at: start)
        #expect(state.current?.isPlaying == true)
        state.receive(observation(2, 0, paused: true), from: a, at: start)
        #expect(state.command(for: old, at: start) == nil)
        let paused = try #require(state.current)
        #expect(state.command(for: paused, at: start)?.action == .play)
        #expect(state.command(for: paused, at: start + .seconds(2))?.request == 3)
        state.receive(observation(3, 1000, alternate: true, readOnly: true), from: a, at: start + .seconds(2))
        state.receive(.clear(id: first, seq: 4), from: a, at: start + .seconds(2))
        let replacement = try #require(state.current)
        #expect(replacement.id == second)
        #expect(state.command(for: replacement, at: start + .seconds(2)) == nil)
        state.receive(.clear(id: second, seq: 5), from: a, at: start + .seconds(3))
        #expect(state.current == nil)
    }
}
