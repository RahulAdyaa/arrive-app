import CoreAudio
import Foundation
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct SoundOutputTests {
    @Test func onlyTheMacsOwnSpeakersHaveNoName() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn, speaker: UInt32 = 0x6973_706B, jack: UInt32 = 0x6864_706E
        #expect(SoundOutput.label(name: "MacBook Pro Speakers", transport: builtIn, port: speaker) == nil)
        #expect(SoundOutput.label(name: "Speakers", transport: builtIn, port: nil) == nil)
        #expect(SoundOutput.label(name: "External Headphones", transport: builtIn, port: jack) == "External Headphones")
        #expect(SoundOutput.label(name: "AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth, port: nil) == "AirPods Pro")
        #expect(SoundOutput.label(name: " A\nB\u{7} ", transport: nil, port: nil) == "A B")
        #expect(SoundOutput.label(name: "  ", transport: nil, port: nil) == nil)
        #expect(SoundOutput.label(name: String(repeating: "x", count: 90), transport: nil, port: nil)?.count == 24)
    }

    @Test func aNameCannotReorderTheLineOrEndUnmarked() {
        #expect(SoundOutput.label(name: "Pods\u{202E}xyz\u{2066}", transport: nil, port: nil) == "Pods xyz")
        #expect(SoundOutput.label(name: String(repeating: "x", count: 90), transport: nil, port: nil) == String(repeating: "x", count: 23) + "…")
    }

    @Test func aLongArtistLeavesRoomForTheOutput() throws {
        func picture(_ artist: String, _ place: String?) throws -> Data {
            let line = ArtistLine(artist: artist, place: place).font(.system(size: 11)).lineLimit(1).truncationMode(.tail)
                .frame(width: 165, height: 16, alignment: .leading)
            // ImageRenderer needs Metal, which crashes on GitHub's Intel Macs.
            let host = NSHostingView(rootView: line)
            host.frame = CGRect(x: 0, y: 0, width: 165, height: 16)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return try #require(image.tiffRepresentation)
        }
        let long = "North Window with the Harbour Street Orchestra and Friends"
        #expect(try picture(long, "AirPods Pro") != picture(long, "HomePod mini"))
        // Nothing changes for a song on the Mac's own speakers.
        #expect(try picture(long, "AirPods Pro") != picture(long, nil))
    }

    @Test func listensOnlyWhilePlayingAndReportsAChange() {
        var name: String? = "AirPods Pro", changed: (@MainActor () -> Void)?, stops = 0, news = 0
        let output = SoundOutput(read: { name }, watch: { changed = $0; return { stops += 1 } })
        output.onChange = { news += 1 }
        #expect(output.name == nil && changed == nil)
        output.listen(true); output.listen(true)
        #expect(output.name == "AirPods Pro" && news == 0)
        changed?()
        #expect(news == 0)
        name = nil
        changed?()
        #expect(output.name == nil && news == 1)
        name = "Studio Display"
        output.listen(false)
        changed?()
        #expect(output.name == nil && news == 1 && stops == 1)
    }

    @Test func theMusicViewFollowsTheOutput() throws {
        var name: String? = "AirPods Pro", changed: (@MainActor () -> Void)?, watching = false
        let output = SoundOutput(read: { name }, watch: { changed = $0; watching = true; return { watching = false } })
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Output-" + UUID().uuidString)),
                             soundOutput: output, songGap: .zero)
        defer { model.stop() }
        func song(playing: Bool) -> MusicTrack {
            MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window", isPlaying: playing, canControl: true)
        }
        #expect(!watching)
        model.setSong(song(playing: true))
        #expect(watching && model.player?.place == "AirPods Pro")
        name = nil
        changed?()
        #expect(model.player?.place == nil)
        name = "AirPods Pro"
        changed?()
        model.setSong(song(playing: false))
        #expect(model.player?.place == nil)
        model.setSong(nil)
        #expect(!watching)
    }

    /// Read only. Any answer is fine, as long as asking never fails or hangs.
    @Test func readsThisMacsRealOutput() {
        let output = SoundOutput()
        output.listen(true)
        #expect(output.name?.isEmpty != true)
        output.listen(false)
    }
}
