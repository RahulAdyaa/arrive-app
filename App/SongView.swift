import SwiftUI

/// The music view, after macOS's own Now Playing panel. A sound without a
/// title or a button has only the first row.
struct SongView: View {
    let player: SongPlayer
    /// From the middle of play to the middle of back and forward.
    var reach: CGFloat = 88
    var live = false
    var opened: ContinuousClock.Instant?
    var wave: OpenWave?
    /// The cover and the title open the player.
    var link: SourceLink?
    let press: (MusicCommand) -> Void
    @ScaledMetric(relativeTo: .body) private var title: CGFloat = 14
    @ScaledMetric(relativeTo: .body) private var artist: CGFloat = 13
    @ScaledMetric(relativeTo: .body) private var clock: CGFloat = 11

    var body: some View {
        VStack(spacing: 0) {
            SongLabel(player: player, live: live, wave: wave, box: CGSize(width: 64, height: 40), corner: 6, badge: 15,
                      title: title, artist: artist, spacing: 11, leading: 3)
                .frame(minHeight: 40)
                .opens(link, radius: 9, reach: CGSize(width: 6, height: 4))
            if player.isSong {
                SongTimeline(player: player, live: live, opened: opened, text: clock, bar: 10)
                    .frame(minHeight: 14)
                    .padding(.top, 16)
                HStack(spacing: reach - 52) {
                    ForEach(MusicCommand.row, id: \.self) { command in
                        SongButton(player: player, command: command, press: press,
                                   size: command == .playPause ? CGSize(width: 22, height: 28) : CGSize(width: 30, height: 17),
                                   area: CGSize(width: 52, height: 36))
                    }
                }
                .frame(height: 30)
                .padding(.top, 14)
                .present(player.hasButtons)
            }
        }
    }
}

private extension View {
    /// Keeps its place without being seen, pressed or read out.
    @ViewBuilder func present(_ shown: Bool) -> some View {
        opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
    }
}

/// The same song in two lines, below agents or jobs.
struct SongStrip: View {
    let player: SongPlayer
    var live = false
    var opened: ContinuousClock.Instant?
    var wave: OpenWave?
    /// The cover and the title open the player.
    var link: SourceLink?
    let press: (MusicCommand) -> Void

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 14) {
                SongLabel(player: player, live: live, wave: wave, box: CGSize(width: 46, height: 28), corner: 4.5, badge: 12,
                          title: 12, artist: 11, spacing: 9)
                    .opens(link, radius: 7, reach: CGSize(width: 5, height: 3))
                if player.isSong {
                    HStack(spacing: 7) {
                        ForEach(MusicCommand.row, id: \.self) { command in
                            SongButton(player: player, command: command, press: press,
                                       size: command == .playPause ? CGSize(width: 13, height: 17) : CGSize(width: 19, height: 11),
                                       area: CGSize(width: 28, height: 28))
                        }
                    }
                    .present(player.hasButtons)
                }
            }
            .frame(height: 28)
            if player.isSong {
                SongTimeline(player: player, live: live, opened: opened, text: 10, bar: 5).frame(height: 10)
            }
        }
    }
}

private extension MusicCommand {
    static let row: [Self] = [.previous, .playPause, .next]
}

/// Opacities of the ink, on a solid background and on glass.
private extension GlassLook? {
    var title: Double { self == nil ? 0.92 : 1 }
    var second: Double { self == nil ? 0.55 : GlassLook.secondLine }
    var track: Double { self == nil ? 0.14 : 0.18 }
    var filled: Double { self == nil ? 0.58 : GlassLook.secondLine }
}

/// The cover in its own shape, never cropped, with the app as a badge.
struct SongArtwork: View {
    let player: SongPlayer
    let box: CGSize
    let corner: CGFloat
    let badge: CGFloat

    static func size(_ cover: SongCover?, in box: CGSize) -> CGSize {
        guard let image = cover?.image else { return CGSize(width: box.height, height: box.height) }
        let scale = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
        return CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
    }

    var body: some View {
        let size = Self.size(player.cover, in: box)
        if let cover = player.cover {
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            Image(decorative: cover.image, scale: 1).resizable().interpolation(.high)
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .overlay { shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5) }
                .overlay(alignment: .bottomTrailing) {
                    icon.frame(width: badge, height: badge).offset(x: 3, y: 3)
                }
        } else {
            icon.frame(width: size.width, height: size.height)
        }
    }

    @ViewBuilder private var icon: some View {
        if let app = player.sound { SoundAppIcon(app: app) }
        else if let song = player.song { MusicPlayerIcon(source: song.source) }
    }
}

struct ArtistLine: View {
    let artist: String
    let place: String?

    var body: some View {
        if let place {
            HStack(spacing: 0) {
                Text(verbatim: artist)
                // A long artist is cut first, or the output would never show.
                Text(verbatim: " · " + place).layoutPriority(1)
            }
        } else { Text(verbatim: artist) }
    }
}

private struct SongLabel: View {
    let player: SongPlayer
    let live: Bool
    let wave: OpenWave?
    let box: CGSize
    let corner: CGFloat
    let badge: CGFloat
    let title: CGFloat
    let artist: CGFloat
    let spacing: CGFloat
    var leading: CGFloat = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glass) private var glass

    var body: some View {
        HStack(spacing: spacing) {
            SongArtwork(player: player, box: box, corner: corner, badge: badge)
            VStack(alignment: .leading, spacing: leading) {
                Text(verbatim: player.title)
                    .font(.system(size: title, weight: .semibold)).foregroundStyle(scheme.ink(glass.title))
                ArtistLine(artist: player.artist, place: player.place)
                    .font(.system(size: artist)).foregroundStyle(scheme.ink(glass.second))
            }
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            if player.wave { SongWave(player: player, live: live, relay: wave) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [player.name, player.title == player.name ? nil : player.title,
                                            player.artist == player.name ? nil : player.artist,
                                            player.isPlaying ? "Playing" : "Paused",
                                            player.place.map { "on " + $0 }].compactMap { $0 }.joined(separator: ", ")))
    }
}

/// Redraws itself once a second, just after the song's own full second, and
/// only in a settled view. Without a length it keeps its place, empty.
private struct SongTimeline: View {
    private struct Run: Equatable {
        let time: SongTime?
        let live: Bool
    }

    let player: SongPlayer
    let live: Bool
    let opened: ContinuousClock.Instant?
    let text: CGFloat
    let bar: CGFloat
    @State private var ticked = ContinuousClock.now
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glass) private var glass

    private var shown: ContinuousClock.Instant { max(opened ?? ticked, ticked) }

    var body: some View {
        let run = Run(time: player.time, live: live && !player.held)
        HStack(spacing: 10) {
            if let time = player.time {
                let played = time.played(at: shown), left = time.left(at: shown)
                Text(played).fixedSize()
                Capsule().fill(scheme.ink(glass.track))
                    .overlay {
                        Rectangle().fill(scheme.ink(glass.filled))
                            .scaleEffect(x: time.position(at: shown) / time.length, anchor: .leading)
                    }
                    .clipShape(Capsule())
                    .frame(height: bar)
                    .accessibilityElement()
                    .accessibilityLabel("\(played) played, \(left.dropFirst()) left")
                Text(left).fixedSize()
            } else {
                Color.clear
            }
        }
        .font(.system(size: text, weight: .semibold).monospacedDigit())
        .foregroundStyle(scheme.ink(glass.second))
        .task(id: run) {
            guard run.live, let time = run.time else { return }
            while let next = time.nextSecond(after: shown) {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                ticked = .now
            }
        }
    }
}

private struct SongButton: View {
    let player: SongPlayer
    let command: MusicCommand
    let press: (MusicCommand) -> Void
    let size: CGSize
    let area: CGSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glass) private var glass

    private var face: (symbol: String, name: String) {
        switch command {
        case .previous: ("backward.fill", "Previous Track")
        case .next: ("forward.fill", "Next Track")
        case .playPause: player.isPlaying ? ("pause.fill", "Pause") : ("play.fill", "Play")
        }
    }

    var body: some View {
        let offered = player.offers(command)
        // A button that can't work still takes its click. The panel must not
        // open under someone who only wanted the next song.
        Button { if player.can(command) { press(command) } } label: {
            Image(systemName: face.symbol).resizable().scaledToFit()
                .frame(width: size.width, height: size.height)
                .foregroundStyle(scheme.ink(glass.title))
                .frame(width: area.width, height: area.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(SongPress(works: player.can(command)))
        .opacity(offered ? 1 : 0.35)
        .accessibilityLabel("\(face.name) in \(player.name)")
        .accessibilityHint(offered ? "" : "Not available")
        .help(face.name)
    }
}

private struct SongPress: ButtonStyle {
    let works: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed && works
        configuration.label
            .opacity(down ? 0.6 : 1)
            .scaleEffect(down && !reduced ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: down)
    }
}
