import Foundation
import Testing
@testable import Arrive

/// A disposable guard with synthetic data only. No media APIs or real player.
@MainActor private final class AdapterFixture {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    let adapter: NowPlayingAdapter
    var observed: NowPlayingItem?

    init() throws {
        let dir = folder.appendingPathComponent("MacOS")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let helper = dir.appendingPathComponent("ArriveNowPlaying")
        let script = #"""
        #!/bin/sh
        set -e
        cd "$(/usr/bin/dirname "$0")/.."
        test "$PATH" = "/usr/bin:/bin"
        test "$LC_ALL" = C
        test -z "$PERL5LIB$PERL5OPT$MEDIAREMOTEADAPTER_TEST_CLIENT_PATH"
        case "$3" in
          stream)
            echo started >> starts
            trap 'exit 0' TERM INT
            /bin/cat initial
            while [ ! -e stopped ] && [ -f initial ]; do
              if [ -f next ]; then
                /bin/cat next
                /bin/rm next
              fi
              /bin/sleep 0.02
            done
            ;;
          get)
            if [ -n "$4" ]; then
              delay=0
              if [ -f slow-songs ]; then /bin/rm slow-songs; delay=2; fi
              echo "$4" >> asked
              if [ -f fail-songs ]; then exit 124; fi
              /bin/sleep $delay
              /bin/cat songs
              exit 0
            fi
            echo get >> queries
            if [ -f fail-get ]; then exit 124; fi
            if [ -f blocked ]; then
              trap '/bin/cat current; exit 0' TERM
              echo $$ > waiting
              while [ -f blocked ]; do /bin/sleep 0.02 || :; done
            fi
            /bin/cat current
            ;;
          cover)
            # Take the marker before reporting: the test may replace this
            # process right after, and the next one must not turn slow.
            delay=0
            if [ -f slow ]; then /bin/rm slow; delay=2; fi
            echo "cover$4" >> covers
            /bin/sleep $delay
            /bin/cat picture
            ;;
          send)
            echo send >> attempts
            if [ -f fail-send ]; then exit 1; fi
            echo "$4" >> sent
            # Let the stream acknowledge playback before this process exits.
            /bin/sleep 0.15
            ;;
          *) exit 1 ;;
        esac
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        adapter = NowPlayingAdapter(contents: folder)
        adapter.onChange = { [weak self] item in self?.observed = item }
        try write("initial", frame())
        try write("current", payload())
    }

    func payload(_ name: String = "One", playing: Bool = true) -> String {
        #"{"bundleIdentifier":"com.brave.Browser","processIdentifier":32,"title":"\#(name)","playing":\#(playing),"supportedCommands":[{"id":1,"enabled":true},{"id":0,"enabled":true},{"id":4,"enabled":true},{"id":5,"enabled":true}]}"#
    }

    func frame(_ name: String = "One", playing: Bool = true) -> String {
        #"{"type":"data","diff":false,"payload":\#(payload(name, playing: playing))}"# + "\n"
    }

    func write(_ file: String, _ value: String = "") throws {
        try value.write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }

    func read(_ file: String) -> String {
        (try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)) ?? ""
    }

    func wait(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !done(), .now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done(), "asked: \(read("queries").split(separator: "\n").count), sent: \(read("sent").split(separator: "\n")), pressing: \(adapter.isPressing)", sourceLocation: sourceLocation)
    }

    func close() {
        adapter.stop()
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor struct NowPlayingAdapterTests {
    @Test func oneAppsSongsAreReadBesideTheStreamAndTheButtons() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        #expect(await f.adapter.songs(of: "com.google.Chrome") == nil && f.read("asked").isEmpty)
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let shown = try #require(f.observed)
        try f.write("songs", "[" + f.payload("Two") + "," + f.payload("Three").replacingOccurrences(of: "32", with: "33") + ",{}]")
        let songs = try #require(await f.adapter.songs(of: "com.google.Chrome"))
        #expect(songs.map(\.title) == ["Two", "Three"] && songs.map(\.pid) == [32, 33])
        #expect(f.read("asked") == "com.google.Chrome\n" && f.observed == shown)
        try f.write("songs", "[]")
        #expect(await f.adapter.songs(of: "com.google.Chrome")?.isEmpty == true)

        // Any number of failures leaves the stream and the buttons alone.
        for reply in ["{}", "null", "x", String(repeating: " ", count: 65_537), "[" + f.payload()] {
            try f.write("songs", reply)
            #expect(await f.adapter.songs(of: "com.google.Chrome") == nil)
        }
        try f.write("fail-songs")
        for _ in 0..<4 { #expect(await f.adapter.songs(of: "com.google.Chrome") == nil) }
        try FileManager.default.removeItem(at: f.folder.appendingPathComponent("fail-songs"))
        try f.write("songs", "[]")
        try f.write("slow-songs")
        let start = ContinuousClock.now
        async let late = f.adapter.songs(of: "com.google.Chrome")
        try await f.wait { f.read("asked").components(separatedBy: "\n").count == 13 }
        f.adapter.perform(.playPause, on: shown)
        #expect(await late == nil)
        let took = start.duration(to: .now)
        #expect(took > .milliseconds(700) && took < .milliseconds(1400), "\(took)")
        try await f.wait { f.read("sent") == "1\n" }
        #expect(f.observed == shown && f.read("starts") == "started\n")

        // Nobody waits for an answer after the end.
        try f.write("slow-songs")
        async let never = f.adapter.songs(of: "com.google.Chrome")
        try await f.wait { f.read("asked").components(separatedBy: "\n").count == 14 }
        f.adapter.stop()
        #expect(await never == nil && start.duration(to: .now) < .seconds(3))
    }

    @Test func aCoverOfOneAppComesFromTheRightProcess() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        func entry(_ pid: Int, _ color: Int) -> String {
            f.payload("Song \(pid)").replacingOccurrences(of: "32", with: "\(pid)").dropLast() +
                #","artworkData":"\#(MadeUpCover.plain(color).base64EncodedString())"}"#
        }
        try f.write("picture", "[" + entry(41, 0xE03030) + "," + entry(42, 0x3080F0) + "]")
        var found: NowPlayingPicture?
        f.adapter.cover(of: "com.google.Chrome", pid: 42) { found = $0 }
        try await f.wait { found != nil }
        #expect(found?.item.pid == 42 && found?.item.title == "Song 42")
        let red = SongCover(data: MadeUpCover.plain(0xE03030)), blue = SongCover(data: MadeUpCover.plain(0x3080F0))
        #expect(found?.cover.fingerprint == blue?.fingerprint && blue?.fingerprint != red?.fingerprint)
        found = nil
        f.adapter.cover(of: "com.google.Chrome", pid: 43) { found = $0 }
        try await f.wait { f.read("covers") == "covercom.google.Chrome\ncovercom.google.Chrome\n" }
        try await Task.sleep(for: .milliseconds(200))
        #expect(found == nil)
    }

    @Test func queryCurrentBeforeEachActionAndWaitForObservedState() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let pause = try #require(f.observed)
        f.adapter.perform(.playPause, on: pause)
        try await f.wait { f.read("sent") == "1\n" }
        #expect(f.observed?.playing == true)
        try f.write("current", f.payload(playing: false))
        try f.write("next", f.frame(playing: false))
        try await f.wait { f.observed?.playing == false }
        let play = try #require(f.observed)
        f.adapter.perform(.playPause, on: pause)
        f.adapter.perform(.playPause, on: play)
        try await f.wait { f.read("sent") == "1\n0\n" }
        #expect(f.observed?.playing == false && f.read("starts") == "started\n")
        #expect(f.read("queries") == "get\nget\n")
    }

    @Test func backAndForwardCheckTheCurrentPlayerFirst() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let first = try #require(f.observed)
        // One at a time: these three arrive while the first is running.
        f.adapter.perform(.next, on: first)
        f.adapter.perform(.next, on: first)
        f.adapter.perform(.previous, on: first)
        f.adapter.perform(.playPause, on: first)
        try await f.wait { f.read("sent") == "4\n" }
        try await Task.sleep(for: .milliseconds(300))
        // The helper may take longer to end than to send.
        try await f.wait { !f.adapter.isPressing }
        #expect(f.read("sent") == "4\n" && f.read("queries") == "get\n")
        f.adapter.perform(.previous, on: first)
        try await f.wait { f.read("sent") == "4\n5\n" && !f.adapter.isPressing }

        // Pausing in between is fine. No longer offering it is not.
        try f.write("current", f.payload(playing: false))
        f.adapter.perform(.next, on: first)
        try await f.wait { f.read("sent") == "4\n5\n4\n" && !f.adapter.isPressing }
        try f.write("current", f.payload().replacingOccurrences(of: #"{"id":4,"enabled":true}"#, with: #"{"id":4,"enabled":false}"#))
        f.adapter.perform(.next, on: first)
        try await f.wait { f.observed != first }
        #expect(f.observed?.sameItem(as: first) == true)

        // The next song came first.
        try f.write("current", f.payload("Two"))
        f.adapter.perform(.previous, on: first)
        try await f.wait { f.observed?.title == "Two" }
        f.adapter.perform(.previous, on: first)
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.read("sent") == "4\n5\n4\n" && f.read("starts") == "started\n")
    }

    @Test func changedCurrentPlayerOrNewStreamFrameRejectsStaleClick() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let first = try #require(f.observed)
        try f.write("blocked")
        f.adapter.perform(.playPause, on: first)
        try await f.wait { !f.read("queries").isEmpty }
        try f.write("next", f.frame("Two"))
        try await f.wait { f.observed?.title == "Two" }
        try FileManager.default.removeItem(at: f.folder.appendingPathComponent("blocked"))
        try await Task.sleep(for: .milliseconds(160))
        #expect(f.read("sent").isEmpty && f.observed?.title == "Two")
        let other = f.payload("Two").replacingOccurrences(of: "com.brave.Browser", with: "com.spotify.client")
        try f.write("current", other)
        let second = try #require(f.observed)
        f.adapter.perform(.playPause, on: second)
        try await f.wait { f.observed?.bundleID == "com.spotify.client" }
        #expect(f.read("sent").isEmpty)
    }

    @Test func lateQueryCannotSendAndTheNextClickStillWorks() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        try f.write("blocked")
        f.adapter.perform(.playPause, on: try #require(f.observed))
        // The helper tries to return a valid response on termination.
        try await f.wait { !f.read("waiting").isEmpty }
        let pid = try #require(pid_t(f.read("waiting").trimmingCharacters(in: .whitespacesAndNewlines)))
        try await f.wait { kill(pid, 0) == -1 && errno == ESRCH }
        try FileManager.default.removeItem(at: f.folder.appendingPathComponent("blocked"))
        try f.write("next", f.frame("Two", playing: false))
        try await f.wait { f.observed?.title == "Two" }
        #expect(f.read("queries") == "get\n" && f.read("attempts").isEmpty)
        try f.write("current", f.payload("Two", playing: false))
        f.adapter.perform(.playPause, on: try #require(f.observed))
        try await f.wait { f.read("sent") == "0\n" }
        #expect(f.read("queries") == "get\nget\n" && f.read("starts") == "started\n")

        // The successful command starts a new streak. It must take three
        // further failures to disable controls, even after the timeout.
        try f.write("fail-get")
        let play = try #require(f.observed)
        try await f.wait {
            if f.observed == nil { return true }
            f.adapter.perform(.playPause, on: play)
            return false
        }
        #expect(f.read("queries") == String(repeating: "get\n", count: 5))
        #expect(f.read("sent") == "0\n")
    }

    @Test(arguments: ["get", "send"])
    func threeConsecutiveFailedClicksDisableTheStream(_ command: String) async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let item = try #require(f.observed)
        try f.write("fail-" + command)
        // Rapid duplicate clicks are ignored while a request is in flight.
        // A valid get must not reset the count between unsuccessful sends.
        try await f.wait {
            if f.observed == nil { return true }
            f.adapter.perform(.playPause, on: item)
            return false
        }
        #expect(f.read("attempts") == (command == "send" ? "send\nsend\nsend\n" : ""))
        f.adapter.stop()
        f.adapter.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(f.read("starts") == "started\n" && f.observed == nil)
        #expect(f.read("queries") == "get\nget\nget\n" && f.read("sent").isEmpty)
    }

    @Test(arguments: ["oversize", "malformed", "exit"])
    func unexpectedStopDisablesFurtherStarts(_ reason: String) async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        switch reason {
        case "exit": try f.write("stopped")
        case "oversize": try f.write("next", String(repeating: "x", count: 65_537))
        default: try f.write("next", "invalid\n")
        }
        try await f.wait { f.observed == nil }
        f.adapter.stop()
        f.adapter.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(f.read("starts") == "started\n" && f.observed == nil)
    }

    @Test func ordinarySleepAndWakeAllowOneNewStream() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        f.adapter.stop()
        try f.write("initial", f.frame("New"))
        f.adapter.start()
        try await f.wait { f.observed?.title == "New" }
        #expect(f.read("starts") == "started\nstarted\n")
    }

    private func picture(_ data: Data, title: String = "One", in f: AdapterFixture) throws {
        let start = f.payload(title).dropLast()
        try f.write("picture", start + #","artworkMimeType":"image/png","artworkData":"\#(data.base64EncodedString())"}"#)
    }

    @Test func coverArrivesWithItsItemAndLeavesCommandsAlone() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        var found: (item: NowPlayingItem, cover: SongCover)?
        try picture(MadeUpCover.sunset, in: f)
        f.adapter.cover { found = $0 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(found == nil && f.read("covers").isEmpty)
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let item = try #require(f.observed)
        f.adapter.cover { found = $0 }
        try await f.wait { found != nil }
        #expect(found?.item.sameItem(as: item) == true && found?.cover.image.width == 132)
        #expect(f.read("covers") == "cover\n" && f.read("queries").isEmpty)

        // The newest request wins, and a slow one never answers later.
        found = nil
        var late = false
        try f.write("slow")
        f.adapter.cover { _ in late = true }
        try await f.wait { f.read("covers") == "cover\ncover\n" }
        f.adapter.perform(.playPause, on: item)
        f.adapter.cover { found = $0 }
        try await f.wait { found != nil && f.read("sent") == "1\n" }
        #expect(!late && f.read("starts") == "started\n")
        f.adapter.cover { _ in late = true }
        f.adapter.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!late)
    }

    @Test func badCoversNeverStopTheStreamOrTheButton() async throws {
        let f = try AdapterFixture()
        defer { f.close() }
        f.adapter.start()
        try await f.wait { f.observed != nil }
        let item = try #require(f.observed)
        var replies = 0
        func ask(_ count: Int) async throws {
            f.adapter.cover { _ in replies += 1 }
            try await f.wait { f.read("covers") == String(repeating: "cover\n", count: count) }
            try await Task.sleep(for: .milliseconds(120))
        }
        try f.write("picture", "null")
        try await ask(1)
        try f.write("picture", f.payload())
        try await ask(2)
        try picture(Data("not a picture".utf8), in: f)
        try await ask(3)
        try f.write("picture", "invalid")
        try await ask(4)
        // Just over the limit for one reply.
        try picture(MadeUpCover.sunset + Data(count: 3_150_000), in: f)
        try await ask(5)
        try picture(MadeUpCover.sunset, in: f)
        try f.write("slow")
        try await ask(6)
        try await Task.sleep(for: .milliseconds(2100))
        #expect(replies == 0)
        f.adapter.perform(.playPause, on: item)
        try await f.wait { f.read("sent") == "1\n" }
        #expect(f.observed == item && f.read("starts") == "started\n")
        // Almost as large, and fine.
        try picture(MadeUpCover.sunset + Data(count: 3_000_000), in: f)
        f.adapter.cover { _ in replies += 1 }
        try await f.wait { replies == 1 }
    }
}
