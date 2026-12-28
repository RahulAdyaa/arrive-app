import Foundation
import Testing
@testable import Arrive

struct SongTimeTests {
    private let now = ContinuousClock.now
    private let wall = Date(timeIntervalSince1970: 1_800_000_000)

    /// A reading taken `age` seconds before `now`.
    private func fields(_ elapsed: Any?, of length: Any?, age: Double? = 0, speed: Any? = nil) -> [String: Any] {
        var raw: [String: Any] = [:]
        raw["durationMicros"] = length
        raw["elapsedTimeMicros"] = elapsed
        raw["timestampEpochMicros"] = age.map { ((wall.timeIntervalSince1970 - $0) * 1e6).rounded(.down) }
        raw["playbackRate"] = speed
        return raw
    }

    private func time(_ elapsed: Any? = 65_000_000, of length: Any? = 200_000_000, age: Double? = 0, speed: Any? = nil,
                      playing: Bool = true, after last: SongTime? = nil, later: Double = 0) -> SongTime? {
        SongTime(fields(elapsed, of: length, age: age, speed: speed), playing: playing, after: last,
                 wall: wall + later, now: now + .seconds(later))
    }

    private func position(_ time: SongTime?, _ seconds: Double = 0) -> Double? {
        time.map { ($0.position(at: now + .seconds(seconds)) * 1000).rounded() / 1000 }
    }

    @Test func positionRunsFromThePlayersOwnReading() throws {
        #expect(position(time()) == 65 && position(time(), 10) == 75)
        #expect(position(time(age: 4.5)) == 69.5)
        #expect(position(time(65_250_000.0, of: 200_400_000.5), 1) == 66.25)
        #expect(position(time(speed: 1.5), 10) == 80)
        #expect(position(time(speed: 2), 10) == 85)
        #expect(position(time(speed: 0), 10) == 65)
        // Paused: the last reading, whatever its speed and age.
        #expect(position(time(age: 90, speed: 1, playing: false), 30) == 65)
        // Never before the start or past the end.
        #expect(position(time(-5_000_000)) == 0)
        #expect(position(time(), 500) == 200 && position(time(age: 9000)) == 200)
        // No moment: count from its arrival. One from the future is new.
        #expect(position(time(age: nil), 3) == 68 && position(time(age: -30), 3) == 68)
        // Without a usable speed the song plays normally.
        for speed: Any in [true, "2", 1e9, -1e9] { #expect(position(time(speed: speed), 10) == 75) }
    }

    @Test func onlyASongWithAUsableLengthHasTime() {
        for length: Any? in [nil, 0, -1, 86_400_000_001, 9e30, true, "200000000", NSNull()] {
            #expect(time(of: length) == nil, "\(String(describing: length))")
        }
        for elapsed: Any? in [nil, true, "1", NSNull()] { #expect(time(elapsed) == nil) }
        #expect(time(of: 86_400_000_000) != nil && time(0, of: 1) != nil)
    }

    @Test func anUnchangedReadingKeepsRunningThroughPausesAndClockChanges() throws {
        let first = try #require(time())
        // The Mac's clock jumps an hour. The reading didn't change.
        let raw = fields(65_000_000, of: 200_000_000)
        #expect(SongTime(raw, playing: true, after: first, wall: wall + 3600, now: now + .seconds(5)) == first)
        // Some players say that they paused before they say where.
        let paused = try #require(time(playing: false, after: first, later: 10))
        #expect(position(paused, 60) == 75)
        let resumed = try #require(time(after: paused, later: 60))
        #expect(position(resumed, 60) == 75 && position(resumed, 70) == 85)
        let faster = try #require(time(speed: 2, after: resumed, later: 70))
        #expect(position(faster, 80) == 105)
        // A new reading wins.
        let jump = try #require(time(10_000_000, age: -80, after: faster, later: 80))
        #expect(position(jump, 81) == 11)
    }

    @Test func labelsAlwaysAddUpToTheLength() throws {
        func labels(_ seconds: Double, of length: Double) throws -> [String] {
            let song = try #require(time(seconds * 1e6, of: length * 1e6, playing: false))
            return [song.played(at: now), song.left(at: now)]
        }
        #expect(try labels(0, of: 200) == ["0:00", "−3:20"])
        #expect(try labels(115.9, of: 200.7) == ["1:55", "−1:25"])
        #expect(try labels(59.999, of: 61) == ["0:59", "−0:02"])
        #expect(try labels(60, of: 61) == ["1:00", "−0:01"])
        #expect(try labels(3599, of: 7352) == ["59:59", "−1:02:33"])
        #expect(try labels(3600, of: 7200) == ["1:00:00", "−1:00:00"])
        #expect(try labels(200.7, of: 200.7) == ["3:20", "−0:00"])
        func seconds(_ label: String) -> Int {
            label.drop { $0 == "−" }.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? -9999) }
        }
        for tenth in stride(from: 0, through: 7300, by: 7) {
            let pair = try labels(Double(tenth) / 2, of: 3650.4)
            #expect(seconds(pair[0]) + seconds(pair[1]) == 3650)
        }
    }

    @Test func ticksJustAfterTheSongsOwnSecond() throws {
        for (elapsed, speed) in [(65_250_000.0, 1.0), (65_999_990, 1), (0, 0.5), (65_250_000, 2), (3_100_000, 1.25)] {
            let song = try #require(time(elapsed, speed: speed))
            var moment = now
            for _ in 0..<40 {
                let next = try #require(song.nextSecond(after: moment))
                let wait = moment.duration(to: next)
                #expect(wait > .zero && wait <= .seconds(1 / speed + 0.03))
                #expect(Int(song.position(at: next)) == Int(song.position(at: moment)) + 1)
                moment = next
            }
        }
        // A very fast one still draws at most about twice a second.
        let fast = try #require(time(speed: 8))
        #expect(now.duration(to: try #require(fast.nextSecond(after: now))) > .seconds(0.45))
        #expect(try #require(time(playing: false)).nextSecond(after: now) == nil)
        #expect(try #require(time(200_000_000)).nextSecond(after: now) == nil)
    }
}

struct SongClockTests {
    private func report(_ title: String, _ elapsed: Double?, stamp: Double = 0, length: Double = 200, playing: Bool = true,
                        pid: Int = 42, speed: Double? = nil) throws -> NowPlayingItem {
        var data: [String: Any] = ["bundleIdentifier": "com.google.Chrome", "processIdentifier": pid,
                                   "title": title, "playing": playing]
        if let elapsed {
            data["elapsedTimeMicros"] = elapsed * 1e6
            data["timestampEpochMicros"] = ((Date.now.timeIntervalSince1970 + stamp) * 1e6).rounded(.down)
            data["durationMicros"] = length * 1e6
            data["playbackRate"] = speed
        }
        return try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: data)))
    }

    @Test func anAgreeingReadingChangesNothing() throws {
        var clock = SongClock()
        clock.read(try report("One", 30))
        let first = try #require(clock.time)
        clock.read(try report("One", 30.8))
        #expect(clock.time == first)
        clock.read(try report("One", 20, stamp: -10))
        #expect(clock.time == first)
        // Small steps never add up to a wrong clock.
        clock.read(try report("One", 31.6))
        let second = try #require(clock.time)
        #expect(second != first && abs(second.position(at: .now) - 31.6) < 0.1)
        clock.read(try report("One", 31.6, length: 260))
        #expect(clock.time?.length == 260)
        clock.read(try report("One", 31.6, length: 260, speed: 2))
        #expect(clock.time?.speed == 2)
        clock.read(try report("One", 31.6, length: 260, playing: false))
        #expect(clock.time?.speed == 0)
        clock.read(try report("One", nil))
        #expect(clock.time == nil)
    }

    @Test func theLastSongsTimeIsNeverShownUnderANewTitle() throws {
        func stale(_ title: String, _ time: String = #""elapsedTimeMicros":90000000,"timestampEpochMicros":1800000000000000"#,
                   length: Int = 200_000_000) throws -> NowPlayingItem {
            try #require(try NowPlayingDecoder.snapshot(Data(#"{"bundleIdentifier":"com.google.Chrome","processIdentifier":42,"title":"\#(title)","playing":true,"durationMicros":\#(length),\#(time)}"#.utf8)))
        }
        var clock = SongClock()
        clock.read(try stale("One"))
        #expect(clock.time != nil)
        clock.read(try stale("Two"))
        #expect(clock.time == nil)
        // Even when the new length comes first, or nothing at all in between.
        clock.read(try stale("Two", length: 150_000_000))
        #expect(clock.time == nil)
        clock.read(nil)
        clock.read(try report("Two", nil))
        clock.read(try stale("Two"))
        #expect(clock.time == nil)
        clock.read(try report("Two", 0.4))
        #expect(try #require(clock.time).position(at: .now) < 1)
        clock.read(try stale("Three"))
        #expect(clock.time != nil)
    }

    /// Measured in Chrome and Brave: for half a second after a skip, the old
    /// song's position comes with the new title and a fresh moment.
    @Test func theLastPositionWithAFreshMomentWaitsForTheNextReading() throws {
        var clock = SongClock()
        clock.read(try report("One", 40, stamp: -3))
        clock.read(try report("Two", 40))
        #expect(clock.time == nil)
        clock.read(try report("Two", 5))
        #expect(abs(try #require(clock.time).position(at: .now) - 5) < 0.1)
        // Both started at zero. With another length that is the new song's own start.
        clock.read(try report("Three", 0, stamp: -30))
        clock.read(try report("Four", 0, length: 180))
        #expect(try #require(clock.time).position(at: .now) < 0.1)
        // With the same length it may as well be a late title for the same song.
        clock.read(try report("Five", 0, stamp: -30))
        let before = try #require(clock.time)
        clock.read(try report("Six", 0))
        #expect(clock.time == nil)
        clock.settle(.now + .seconds(2.1))
        #expect(clock.time == before)
    }
}

/// What Chromium sends, at made-up moments: on any change of a title, artist,
/// album or cover it repeats the last position under a fresh timestamp.
struct RepeatedSongTimeTests {
    private struct Player {
        let start = ContinuousClock.now
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = SongClock()
        var last: SongTime?

        /// `read` is the moment of the reading. Without one it is fresh.
        mutating func send(_ title: String, _ elapsed: Double?, at seconds: Double, read: Double? = nil, artist: String? = nil,
                           album: String? = nil, length: Double = 200, playing: Bool = true, pid: Int = 42) throws {
            var data: [String: Any] = ["bundleIdentifier": "com.google.Chrome", "processIdentifier": pid,
                                       "title": title, "playing": playing]
            data["artist"] = artist
            data["album"] = album
            var item = try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: data)))
            item.time = elapsed.flatMap {
                SongTime(["durationMicros": length * 1e6, "elapsedTimeMicros": $0 * 1e6, "playbackRate": 1,
                          "timestampEpochMicros": ((wall.timeIntervalSince1970 + (read ?? seconds)) * 1e6).rounded()],
                         playing: playing, after: last, wall: wall + seconds, now: start + .seconds(seconds))
            }
            last = item.time
            clock.read(item, now: start + .seconds(seconds))
        }

        mutating func nothing(at seconds: Double) {
            last = nil
            clock.read(nil, now: start + .seconds(seconds))
        }

        /// The app's own timer, if the clock asked for one by then.
        mutating func wait(until seconds: Double) {
            if let due = clock.due, due <= start + .seconds(seconds) { clock.settle(due) }
        }

        func shown(_ seconds: Double) -> Double? {
            clock.time.map { ($0.position(at: start + .seconds(seconds)) * 100).rounded() / 100 }
        }
    }

    // MARK: A late title

    @Test func aLateTitleHidesTheTimeForTwoSecondsAtMost() throws {
        var player = Player()
        try player.send("Tab", 90, at: 0)
        try player.send("Song", 90, at: 2)
        try player.send("Song", 90, at: 2.01, artist: "Artist")
        try player.send("Song", 90, at: 2.02, artist: "Artist", album: "Album")
        #expect(player.shown(2.02) == nil)
        player.wait(until: 3.9)
        #expect(player.shown(3.9) == nil)
        player.wait(until: 4.1)
        #expect(player.shown(4.1) == 94.1 && player.shown(60) == 150)
        #expect(player.clock.due == nil)
        // A cover for the same title a little later.
        try player.send("Song", 90, at: 4.6, artist: "Artist", album: "Album")
        #expect(player.shown(4.6) == 94.6)
    }

    @Test func aNewReadingEndsTheWaitAtOnce() throws {
        for playing in [true, false] {
            var player = Player()
            try player.send("One", 90, at: 0)
            try player.send("Two", 90, at: 10)
            #expect(player.shown(10) == nil && player.clock.due != nil)
            try player.send("Two", 5, at: 10.5, playing: playing)
            #expect(player.shown(10.5) == 5 && player.clock.due == nil)
            player.wait(until: 20)
            #expect(player.shown(20) == (playing ? 14.5 : 5))
        }
    }

    @Test func aTitleJustAfterTheStartNeitherWaitsNorJumps() throws {
        var player = Player()
        try player.send("Tab", 0, at: 0)
        try player.send("Song", 0, at: 2.2)
        #expect(player.shown(2.2) == 2.2 && player.clock.due == nil)
        #expect(player.shown(30) == 30)
    }

    @Test func aTitleChangeLateInASongNeverRestartsIt() throws {
        var player = Player()
        try player.send("Video", 0, at: 0, length: 900)
        try player.send("(1) Video", 0, at: 300, length: 900)
        #expect(player.shown(300) == nil)
        player.wait(until: 302)
        #expect(player.shown(302) == 302)
    }

    // MARK: The next song

    @Test func aFinishedSongNeverShowsUnderTheNextTitle() throws {
        var player = Player()
        try player.send("One", 150, at: 0)
        try player.send("Two", 150, at: 60)
        player.wait(until: 70)
        #expect(player.shown(70) == nil)
        try player.send("Two", 0, at: 71)
        #expect(player.shown(72) == 1)
        // Both from zero with one length: the second one's own start.
        try player.send("Three", 0, at: 280)
        #expect(player.shown(280) == nil)
        player.wait(until: 282)
        #expect(player.shown(283) == 3)
    }

    @Test func aPausedSongNeverShowsUnderTheNextTitle() throws {
        var player = Player()
        try player.send("One", 90, at: 0, playing: false)
        try player.send("Two", 90, at: 10, playing: false)
        player.wait(until: 60)
        #expect(player.shown(60) == nil && player.clock.due == nil)
        // Resuming at the same spot is new.
        try player.send("Two", 90, at: 61)
        #expect(player.shown(61) == 90 && player.shown(71) == 100)
    }

    /// Some players say that they paused before they say where.
    @Test func aPauseWithoutANewPositionStillStopsTheTime() throws {
        var player = Player()
        try player.send("One", 5, at: 0)
        try player.send("One", 5, at: 2, read: 0, playing: false)
        #expect(player.shown(2) == 7 && player.shown(30) == 7)
        try player.send("One", 5, at: 30, read: 0)
        #expect(player.shown(40) == 17)
        // During the wait nothing says where the new title is.
        try player.send("Two", 5, at: 50)
        try player.send("Two", 5, at: 51, read: 50, playing: false)
        player.wait(until: 60)
        #expect(player.shown(60) == nil)
        try player.send("Two", 5, at: 61, read: 50)
        player.wait(until: 70)
        #expect(player.shown(70) == nil)
        try player.send("Two", 12, at: 71)
        #expect(player.shown(72) == 13)
    }

    // MARK: The same song again

    @Test func theSameSongIsBackAtOnceAfterAMomentWithoutIt() throws {
        for (playing, back, position) in [(true, 20.0, 110.0), (false, 20, 90), (true, 300, 200)] {
            for otherPlayer in [false, true] {
                var player = Player()
                try player.send("One", 90, at: 0, playing: playing)
                if otherPlayer { try player.send("Else", 12, at: 10, pid: 43) } else { player.nothing(at: 10) }
                #expect(player.shown(10) == (otherPlayer ? 12 : nil))
                try player.send("One", 90, at: back, read: 0, playing: playing)
                #expect(player.shown(back) == position && player.clock.due == nil)
            }
        }
        // It lost only its time for a moment.
        var player = Player()
        try player.send("One", 90, at: 0)
        try player.send("One", nil, at: 5)
        #expect(player.shown(5) == nil)
        try player.send("One", 90, at: 6, read: 0)
        #expect(player.shown(6) == 96)
    }

    @Test func aPausedPositionSurvivesAMomentWithoutThePlayer() throws {
        // The pause itself brought no new position. Only the clock knows it.
        var player = Player()
        try player.send("One", 90, at: 0)
        try player.send("One", 90, at: 10, read: 0, playing: false)
        #expect(player.shown(10) == 100)
        player.nothing(at: 20)
        try player.send("One", 90, at: 21, read: 0, playing: false)
        #expect(player.shown(21) == 100)
    }

    @Test func afterAMomentWithoutAPlayerANewSongFromZeroCountsAtOnce() throws {
        var player = Player()
        try player.send("One", 0, at: 0)
        player.nothing(at: 100)
        try player.send("Two", 0, at: 100.5)
        #expect(player.shown(101.5) == 1 && player.clock.due == nil)
    }

    @Test func aLateCoverMovesNothingButARestartDoes() throws {
        for start in [0.0, 5] {
            var player = Player()
            try player.send("One", start, at: 0)
            try player.send("One", start, at: 2.5)
            #expect(player.shown(2.5) == start + 2.5)
            try player.send("One", start, at: 4)
            #expect(player.shown(4) == start)
        }
        var loop = Player()
        try loop.send("One", 0, at: 0)
        #expect(loop.shown(250) == 200)
        try loop.send("One", 0, at: 250)
        #expect(loop.shown(251) == 1)
    }
}
