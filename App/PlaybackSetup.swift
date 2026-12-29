import AppKit
import SwiftUI

enum PlaybackHelp: Equatable, Hashable {
    case audioDenied, checkAudio, spotifyDenied

    var label: String {
        switch self {
        case .audioDenied: "Audio access denied"
        case .checkAudio: "No audio signal"
        case .spotifyDenied: "Spotify access denied"
        }
    }

    var destination: String {
        self == .spotifyDenied ? "Automation" : "Screen & System Audio Recording"
    }

    var settingsURL: URL {
        let pane: String
        if self == .spotifyDenied { pane = "Privacy_Automation" }
        else if #available(macOS 26, *) { pane = "Privacy_AudioCapture" }
        else { pane = "Privacy_ScreenCapture" }
        return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)")!
    }

    var instructions: String {
        let action = self == .spotifyDenied ? "Enable Spotify under Arrive." : "Allow Arrive to access system audio."
        return "Privacy & Security → \(destination). \(action)"
    }
}

enum PlaybackSetup {
    static let title = "Show what’s playing"
    static let nowPlayingDisclosure = "Arrive reads titles, artists and covers from other apps and saves nothing."
    static let disclosure = """
    Arrive checks sound from every app, including calls, videos and all Chrome tabs. It measures loudness only.

    \(nowPlayingDisclosure)
    """
}

struct PlaybackSetupCard: View {
    let turnOn: () -> Void
    var declineNowPlaying: (() -> Void)?
    private var nowPlayingOnly: Bool { declineNowPlaying != nil }

    var body: some View {
        HStack(spacing: 12) {
            ArriveMark().frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(nowPlayingOnly ? "Play and pause other apps" : PlaybackSetup.title)
                    .font(.system(size: 14, weight: .semibold))
                Text(nowPlayingOnly ? PlaybackSetup.nowPlayingDisclosure : "See titles, controls and live audio levels.")
                    .font(.system(size: 12)).foregroundStyle(.second)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 3) {
                Button(action: turnOn) {
                    Text("Turn On").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 30)
                        .background(Color.indigo, in: Capsule())
                        .contentShape(Capsule())
                }
                .accessibilityHint(nowPlayingOnly ? PlaybackSetup.nowPlayingDisclosure :
                                   "Review music and audio access before turning it on.")
                if let declineNowPlaying {
                    Button(action: declineNowPlaying) {
                        Text("Not Now").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.second)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 22)
                            .contentShape(Rectangle())
                    }
                    .accessibilityHint("Dismiss this offer. You can enable Show Now Playing in Settings, under Music and Sound.")
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 16)
    }
}

struct PlaybackHelpRow: View {
    let issues: [PlaybackHelp]
    let expanded: Bool
    let open: (PlaybackHelp) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(issues, id: \.self) { issue in
                Button { open(issue) } label: {
                    let layout = expanded ? AnyLayout(VStackLayout(spacing: 7)) : AnyLayout(HStackLayout(spacing: 5))
                    layout {
                        HStack(spacing: 5) {
                            Image(systemName: issue == .spotifyDenied ? "music.note" : "speaker.slash.fill")
                                .foregroundStyle(.orange)
                            Text(issue.label).fontWeight(.semibold)
                        }
                        if !expanded && issues.count == 1 { Spacer(minLength: 4) }
                        HStack(spacing: 4) {
                            Text(issue == .checkAudio ? "Check access" : (expanded ? "Open Settings" : "Settings"))
                            Image(systemName: "arrow.up.right")
                        }
                        .foregroundStyle(.cyan)
                    }
                    .font(.system(size: expanded ? 13 : 11))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: expanded ? 72 : 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(issue.label). Open \(issue.destination) settings.")
                .accessibilityHint(issue.instructions)
                .help(issue.instructions)
            }
        }
    }
}
