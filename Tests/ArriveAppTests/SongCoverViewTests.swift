import AppKit
import ArriveIPC
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class CoverPlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var picture: NowPlayingPicture?
    var requests = 0
    func start() {}
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {}
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) {
        requests += 1
        if let picture { reply(picture) }
    }
}

@MainActor struct SongCoverViewTests {
    private let red = SongCover(data: MadeUpCover.plain(0xE03030))!
    private let blue = SongCover(data: MadeUpCover.plain(0x3080F0))!

    private func item(_ app: String, title: String = "One", pid: Int = 42) throws -> NowPlayingItem {
        try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: [
            "bundleIdentifier": app, "processIdentifier": pid, "playing": true, "title": title,
            "artist": "North Window", "contentItemIdentifier": title] as [String: Any])))
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<150 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done())
    }

    @Test func mediaControlsDecideWhetherCoversAreReadAndKept() async throws {
        guard #available(macOS 14.2, *) else { return }
        let name = "ArriveCover-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        for key in ["hasLaunched", "showMusic", "showAnySound"] { defaults.set(true, forKey: key) }
        let player = CoverPlayer()
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: PermissionInput()), nowPlaying: player, songGap: .zero)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        weak var image: CGImage?
        let spotify = try item("com.spotify.client")
        try await {
            let cover = try #require(SongCover(data: MadeUpCover.sunset))
            image = cover.image
            player.picture = (spotify, cover)
            model.setSong(MusicTrack(source: .spotify, title: "One", artist: "North Window", isPlaying: true, canControl: true))
            player.onChange?(spotify)
            try await Task.sleep(for: .milliseconds(1000))
            // Off: today's icon, and nothing is asked for.
            #expect(player.requests == 0 && model.cover == nil)

            model.toggleNowPlaying()
            let before = NotchPeek(model: model)
            #expect(before.player?.song != nil && before.player?.cover == nil)
            var published = 0
            model.onChange = { published += 1 }
            player.onChange?(spotify)
            try await wait { model.cover == cover }
            try await wait { published > 0 }
            #expect(player.requests == 1 && NotchPeek(model: model).player?.cover == cover)
            #expect(NotchPeek(model: model) != before)
            model.onChange = nil
            player.picture = nil
        }()
        #expect(image != nil)
        model.toggleNowPlaying()
        #expect(model.cover == nil && NotchPeek(model: model).player?.cover == nil)
        try await wait { image == nil }

        // A browser's own card follows the same rules. Plain sound has no cover.
        model.toggleNowPlaying()
        model.setSong(nil)
        let video = try item("com.brave.Browser")
        player.picture = (video, blue)
        model.setSound(SoundApp(key: "com.brave.Browser", name: "Brave", path: "", pid: 42))
        player.onChange?(video)
        try await wait { model.cover == blue }
        #expect(NotchPeek(model: model).player?.cover == blue)
        player.onChange?(nil)
        #expect(model.displaySound != nil && model.nowPlayingCard == nil && model.cover == nil)
        model.setSound(nil)
        #expect(NotchPeek(model: model).player?.cover == nil)
    }

    private func pixels(_ view: some View, size: CGSize) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(.black).environment(\.colorScheme, .dark))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = size
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    @Test func coverReplacesTheIconAndKeepsTheAppAsABadge() throws {
        _ = NSApplication.shared
        let song = MusicTrack(source: .spotify, title: "One", artist: "North Window", isPlaying: true, canControl: true)
        let app = SoundApp(key: "browser", name: "Browser", path: "", pid: 1)
        let card = NowPlayingCard(title: "One", artist: nil, playing: true, action: nil)
        for full in [true, false] {
            for sound in [true, false] {
                let size = full ? CGSize(width: 300, height: 114) : CGSize(width: 408, height: 45)
                func view(_ cover: SongCover?) -> AnyView {
                    let player = sound ? SongPlayer(sound: app, card: card, cover: cover) : SongPlayer(song: song, cover: cover)
                    return full ? AnyView(SongView(player: player) { _ in }) : AnyView(SongStrip(player: player) { _ in })
                }
                let with = try pixels(view(red), size: size), without = try pixels(view(nil), size: size)
                func reds(_ image: NSBitmapImageRep) -> [CGPoint] {
                    (0..<image.pixelsHigh).flatMap { y in (0..<image.pixelsWide / 2).compactMap { x in
                        guard let color = image.colorAt(x: x, y: y), color.redComponent > 0.7,
                              color.greenComponent < 0.35, color.blueComponent < 0.35 else { return nil }
                        return CGPoint(x: x, y: y)
                    } }
                }
                #expect(reds(without).isEmpty)
                let found = reds(with)
                let side = full ? 80.0 : 56
                let left = found.map(\.x).min() ?? 0, right = found.map(\.x).max() ?? 0
                #expect(abs(right - left + 1 - side) <= 2)
                // Rounded corners and the badge take some of the square.
                #expect(CGFloat(found.count) > side * side * 0.6 && CGFloat(found.count) < side * side * 0.95)
            }
        }
    }
}
