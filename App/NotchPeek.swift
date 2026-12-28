import ArriveIPC
import SwiftUI
import HubCore

/// Snapshot the three visible rows, but count all jobs for the camera band.
/// No log contents or changing heartbeat timestamps belong in this snapshot.
struct NotchPeek: Equatable {
    /// Chosen on opening and kept until the pointer leaves, so that nothing
    /// moves under it. Without music, rows can still come and go.
    struct Layout: Equatable {
        enum Music: Int { case none, sound, song }
        /// A plain sound can grow into a song. It never shrinks back.
        var music: Music
        let agents: Int
        let jobs: Int
        let more: Bool
        /// The wait card, beside the jobs.
        let companion: Bool
        /// The line for jobs, more agents or a wait group, below the agents.
        let footer: Bool
        let usage: Bool
        let help: Bool
        /// The line for an agent that isn’t connected yet.
        var connect = false
        /// A download with its bar, below the agents. Jobs have their own rows.
        var download = false
        var musicOnly: Bool { music != .none && agents == 0 && jobs == 0 && !companion && !help }
    }

    struct Group: Equatable {
        let ready: Int
        let members: Set<ActivityKey>
        var total: Int { members.count }
        let status: JobStatus
        let isSettled: Bool
        let alertsOn: Bool
        var label: String { "\(ready) of \(total) ready" }
    }

    struct Tally: Equatable {
        let status: JobStatus
        let count: Int
        var name: String {
            switch status {
            case .succeeded: return "done"
            case .lost: return "lost"
            default: return status.label.lowercased()
            }
        }
        var label: String { "\(count) \(name)" }
    }

    let usage: [AgentUsageRow]
    static let usageHeight: CGFloat = 16
    let agents: [AgentRow]
    let extraAgents: Int
    let waiting: Int
    var agentDetails: Bool { !rows.isEmpty || extraAgents > 0 }
    let running: Int
    let rows: [JobPresentation]
    let download: JobPresentation?
    var needsClock: Bool { !agents.isEmpty || rows.contains { $0.stopwatch?.isRunning ?? ($0.status == .running) } }
    let more: Int
    let counts: [Tally]
    // Keep every count for VoiceOver. Only the two highest priorities fit on the wing.
    var headerCounts: ArraySlice<Tally> { counts.prefix(2) }
    let logKeys: Set<ActivityKey>
    let group: Group?
    let selection: Set<ActivityKey>
    var selected: Int { selection.count }
    let waitTitle: String?
    let layout: Layout
    let player: SongPlayer?
    /// "Open Spotify", or nil if nobody knows where the sound comes from.
    let playerOpens: String?
    let offerPlayback: Bool
    let offerNowPlaying: Bool
    let playbackHelp: [PlaybackHelp]
    let connect: String?
    /// The line is about a step that is left with this agent.
    let stepLeft: AgentProvider?
    static let connectHeight: CGFloat = 20
    var helpOnly: Bool { layout.help && layout.music == .none && rows.isEmpty && group == nil }

    @MainActor init(model: HubModel, keeping previous: Layout? = nil) {
        let agentRows = model.agents.rows
        let readings = model.agents.usage.rows
        waiting = agentRows.filter { $0.state == .waiting }.count
        group = model.store.group.map {
            Group(ready: $0.readyCount, members: $0.members, status: $0.status,
                  isSettled: $0.isSettled, alertsOn: model.groupAlertsOn)
        }
        selection = group == nil ? model.selected : []
        // The stopwatch takes a display slot but never enters HubCore or
        // contributes to the job counts, wait group or selection.
        let watch = model.stopwatch
        let total = model.visible.count + (watch == nil ? 0 : 1)
        // Opened without music, the next song waits for the next hover.
        player = previous?.music == Layout.Music.none ? nil : model.player
        playerOpens = player.flatMap { model.place($0)?.label }
        let music: Layout.Music = player.map { $0.isSong ? .song : .sound } ?? .none
        let empty = agentRows.isEmpty && group == nil && total == 0 && model.player == nil
        offerPlayback = empty && model.offersPlayback
        offerNowPlaying = empty && model.playbackHelp.isEmpty && model.offersNowPlaying
        // One question at a time, and it never appears under the pointer.
        let quiet = previous?.connect == false || offerPlayback || offerNowPlaying || !model.playbackHelp.isEmpty
        stepLeft = quiet ? nil : model.agents.unfinished
        let line = quiet ? nil : stepLeft.map { $0.displayName + ": one step left" } ?? AgentHub.unconnectedLine(model.agents.unconnected)
        connect = line
        if var kept = previous, kept.music != .none {
            if music.rawValue > kept.music.rawValue { kept.music = music }
            kept.connect = line != nil
            layout = kept
        } else {
            let waits = group != nil || selection.count >= 2
            let help = agentRows.isEmpty && !model.playbackHelp.isEmpty
            // Only music: no usage line either. It stays in the clicked panel.
            let alone = music != .none && agentRows.isEmpty && total == 0 && !waits && !help
            // Permission cards take priority in the empty layout.
            let usage = !readings.isEmpty && !alone && !help && !offerPlayback && !offerNowPlaying
            // Once open, it stays in its place when it ends.
            let loading = !agentRows.isEmpty && model.visible.contains {
                $0.activity.isDownload && (JobStatus($0) == .running || previous?.download == true)
            }
            var room = readings.isEmpty && line == nil ? 3 : 2
            if loading {
                // It takes a row, wherever the notch isn't high enough for one more.
                let left = Self.maximumHeight - Self.inset - Self.top - 22 - (music == .none ? 0 : 52)
                    - (usage ? Self.usageHeight + 2 : 0) - (line == nil ? 0 : Self.connectHeight + Self.top)
                room = min(room, Int(left / 43) - 1)
            }
            let count = min(agentRows.count, room)
            let others = total - (loading ? 1 : 0)
            // Keep room for both Settings buttons without enlarging the notch.
            // Additional jobs stay reachable via the existing “more” row.
            let jobs = count > 0 ? 0 : min(total, help || usage || line != nil ? 2 : 3)
            layout = Layout(music: music, agents: count, jobs: jobs, more: count == 0 && total > jobs,
                            companion: count == 0 && (music == .none || waits),
                            footer: count > 0 && (others > 0 || agentRows.count > count || waits),
                            usage: usage, help: help, connect: line != nil, download: loading)
        }
        agents = Array(agentRows.prefix(layout.agents))
        extraAgents = agentRows.count - agents.count
        playbackHelp = layout.help ? model.playbackHelp : []
        usage = layout.usage ? readings : []
        let limit = layout.agents > 0 ? (layout.footer ? 1 : 0) : layout.jobs
        // The one that runs. The one that has just ended keeps its place.
        let files = layout.download ? model.visible.filter { $0.activity.isDownload } : []
        let shown = files.first { JobStatus($0) == .running } ?? files.max { $0.activity.effectiveEnd < $1.activity.effectiveEnd }
        download = shown.map { JobPresentation($0, model: model) }
        let jobs = model.visible.filter { $0.activity.key != shown?.activity.key }
        let index = watch == nil ? limit : model.stopwatchInsertionIndex
        var visible = jobs.prefix(index < limit ? limit - 1 : limit).map { JobPresentation($0, model: model) }
        if let watch, index < limit { visible.insert(.stopwatch(watch), at: index) }
        rows = visible
        more = total - rows.count - (download == nil ? 0 : 1)
        let totals = model.visible.reduce(into: [JobStatus: Int]()) { counts, row in
            if !row.activity.key.isClock { counts[JobStatus(row), default: 0] += 1 }
        }
        running = totals[.running] ?? 0
        let order: [JobStatus] = [.failed, .running, .succeeded, .lost, .cancelled]
        counts = order.compactMap { state in totals[state].map { Tally(status: state, count: $0) } }
        logKeys = Set(rows.compactMap { row in
            guard row.status == .failed, row.id.terminalSource == .run,
                  ErrorTail.isAvailable(id: row.id.id, paths: model.paths) else { return nil }
            return row.id
        })
        let selected = selection.count
        if !(layout.agents > 0 ? layout.footer : layout.companion) || group != nil || selected < 2 { waitTitle = nil }
        else if layout.agents > 0 && selected < model.selectable.count { waitTitle = "Wait for \(selected)" }
        else if selected < running { waitTitle = "Wait for \(selected) Jobs" }
        else { waitTitle = selected == 2 ? "Wait for Both" : "Wait for All \(selected)" }
    }

    var canWait: Bool { waitTitle != nil }

    static let width: CGFloat = 470
    static let musicWidth: CGFloat = 360
    static let radius: CGFloat = 24
    static let inset: CGFloat = 12
    static let gap: CGFloat = 7
    /// Three agents, the footer and a song.
    static let maximumHeight: CGFloat = 219
    static let top: CGFloat = 4
    var height: CGFloat {
        if layout.musicOnly { return (layout.music == .song ? 140 : 66) + connectSpace }
        let parts = [cardHeight, layout.agents == 0 && layout.usage ? Self.usageHeight : 0,
                     layout.help && !helpOnly ? 28 : 0].filter { $0 > 0 }
        return parts.reduce(stripHeight + Self.inset + connectSpace) { $0 + $1 + Self.top }
    }
    var connectSpace: CGFloat { layout.connect ? Self.connectHeight + Self.top : 0 }
    /// The song's two lines, or one for a plain sound, with 7 above.
    var stripHeight: CGFloat { [0, 35, 52][layout.music.rawValue] }
    /// The agents, or the jobs with the wait card.
    var cardHeight: CGFloat {
        if layout.agents > 0 {
            return CGFloat(layout.agents * 43 + (layout.footer ? 22 : 0) + (layout.download ? 43 : 0)) + (layout.usage ? Self.usageHeight + 2 : 0)
        }
        if layout.music != .none {
            let jobs = layout.jobs == 0 ? 0 : CGFloat(layout.jobs * 38 + 4 + (layout.more ? 15 : 0))
            return max(jobs, layout.companion ? 80 : 0)
        }
        if layout.usage { return 98 }
        if layout.help { return layout.jobs < 2 ? 78 : 86 }
        // One row has no ring or group action to make room for.
        return [78, 78, 102, 118][layout.jobs]
    }
}

/// The hardware band stays black, including on light desktops. Give each
/// side a separate hard limit so even large counts never cross the camera.
struct NotchPeekView: View {
    let peek: NotchPeek
    let placement: NotchPlacement
    let snapshotDate: Date
    let onPress: () -> Void
    let onWait: () -> Void
    let onToggleAlerts: () -> Void
    let onViewLog: (ActivityKey) -> Void
    var onReveal: (ActivityKey) -> Void = { _ in }
    var onOpen: (ActivityKey) -> Void = { _ in }
    var onSong: (SongPlayer, MusicCommand) -> Void = { _, _ in }
    var onOpenSong: (SongPlayer) -> Void = { _ in }
    var settled = false
    var opened: ContinuousClock.Instant?
    var wave: OpenWave?
    var onNowPlayingOffer: (Bool) -> Void = { _ in }
    var onPlayback: () -> Void = {}
    var onSettings: (PlaybackHelp) -> Void = { _ in }
    var onAgent: (String) -> Void = { _ in }
    var onConnect: (Bool) -> Void = { _ in }
    @Environment(\.glass) private var glass
    private var card: Color { .white.opacity(glass == nil ? 0.07 : 0.08) }

    var body: some View {
        let inset = NotchPeek.inset + 12 // Clear the concave shoulders.
        let available = placement.platformWidth - inset * 2
        let wing = max(0, (available - placement.frame.width) / 2 - 5)
        let jobsWidth = floor((available - NotchPeek.gap) * 0.57)
        VStack(spacing: NotchPeek.top) {
            Button(action: onPress) {
                HStack(spacing: 0) {
                    // Only music: the band beside the camera stays black.
                    if !peek.layout.musicOnly {
                        Text(peek.layout.agents == 0 ? "Arrive" : "Agents")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .frame(width: wing, alignment: .leading)
                            .clipped()
                        Spacer(minLength: 0)
                        if peek.layout.agents == 0 {
                            StateCounts(counts: peek.headerCounts)
                                .frame(width: wing, alignment: .trailing)
                                .clipped()
                        } else {
                            let sessions = peek.agents.count + peek.extraAgents
                            Text(peek.waiting > 0 ? (peek.waiting == 1 ? "1 needs you" : "\(peek.waiting) need you")
                                 : (sessions == 1 ? "1 session" : "\(sessions) sessions"))
                                .font(.system(size: 12, weight: .medium)).lineLimit(1)
                                .foregroundStyle(peek.waiting > 0 ? AnyShapeStyle(AgentBadge.amber) : AnyShapeStyle(.second))
                                .frame(width: wing, alignment: .trailing).clipped()
                        }
                    }
                }
                .frame(width: available, height: placement.frame.height)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(headerLabel)
            if peek.layout.musicOnly {
                Group {
                    if let player = peek.player {
                        SongView(player: player, live: settled, opened: opened, wave: wave, link: link(player)) { onSong(player, $0) }
                    } else { ended }
                }
                .dynamicTypeSize(.large)
                .frame(width: placement.platformWidth - 24 - 36, height: peek.height - peek.connectSpace - 26, alignment: .top)
                .padding(.top, 8 - NotchPeek.top)
                .padding(.bottom, 18 - NotchPeek.inset)
            } else if peek.layout.agents > 0 {
                AgentPeek(peek: peek, now: snapshotDate, open: onAgent, openJob: onOpen, details: onPress,
                          wait: onWait, toggleAlerts: onToggleAlerts)
                    .frame(width: available, height: peek.cardHeight)
            } else if peek.offerPlayback || peek.offerNowPlaying {
                PlaybackSetupCard(turnOn: peek.offerNowPlaying ? { onNowPlayingOffer(true) } : onPlayback,
                                  declineNowPlaying: peek.offerNowPlaying ? { onNowPlayingOffer(false) } : nil)
                    .frame(width: available, height: peek.cardHeight)
                    .background(card, in: RoundedRectangle(cornerRadius: 12))
            } else {
                if !peek.helpOnly && peek.cardHeight > 0 {
                    HStack(spacing: NotchPeek.gap) {
                        HoverJobs(peek: peek, now: snapshotDate, onPress: onPress, onViewLog: onViewLog, onReveal: onReveal, onOpen: onOpen)
                            .frame(width: peek.layout.companion ? jobsWidth : available, height: peek.cardHeight)
                            .background(card, in: RoundedRectangle(cornerRadius: 12))
                        if peek.layout.companion {
                            WaitCard(peek: peek, onPress: onPress, onWait: onWait, onToggle: onToggleAlerts)
                                .frame(width: available - jobsWidth - NotchPeek.gap, height: peek.cardHeight)
                                .background(card, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                if peek.layout.usage {
                    Button(action: onPress) { UsageStrip(rows: peek.usage, compact: true) }
                        .frame(width: available, height: NotchPeek.usageHeight)
                }
                if peek.layout.help {
                    PlaybackHelpRow(issues: peek.playbackHelp, expanded: peek.helpOnly, open: onSettings)
                        .frame(width: available, height: peek.helpOnly ? peek.cardHeight : 28)
                        .background(card, in: RoundedRectangle(cornerRadius: 10))
                }
            }
            if peek.layout.music != .none && !peek.layout.musicOnly {
                Group {
                    if let player = peek.player {
                        SongStrip(player: player, live: settled, opened: opened, wave: wave, link: link(player)) { onSong(player, $0) }
                    } else { ended }
                }
                .dynamicTypeSize(.large)
                // In line with the agent badges or the job marks above.
                .frame(width: available - (peek.layout.agents > 0 ? 14 : 24), height: peek.stripHeight - 7, alignment: .top)
                .padding(.top, 7 - NotchPeek.top)
            }
            if peek.layout.connect {
                Group { if let line = peek.connect { ConnectLine(line: line, button: peek.stepLeft == nil ? "Connect" : "Show", act: onConnect) } else { Color.clear } }
                    .frame(width: peek.layout.musicOnly ? placement.platformWidth - 24 - 36 : available - 14,
                           height: NotchPeek.connectHeight)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(glass == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
        .padding(.bottom, NotchPeek.inset)
    }

    private func link(_ player: SongPlayer) -> SourceLink? {
        peek.playerOpens.map { label in SourceLink(label: label) { onOpenSong(player) } }
    }

    /// The player quit while its layout is still open.
    private var ended: some View {
        Label("Nothing playing", systemImage: "music.note")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.second)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerLabel: String {
        if peek.layout.agents > 0 { return "Show all \(peek.agents.count + peek.extraAgents) agents, \(peek.waiting) waiting" }
        return (["Arrive"] + peek.counts.map(\.label)).joined(separator: ", ")
    }
}

/// One quiet line. Closing it is for good.
private struct ConnectLine: View {
    let line: String
    let button: String
    let act: (Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(line).foregroundStyle(.second).minimumScaleFactor(0.85)
            Button { act(true) } label: {
                Text(button).fontWeight(.semibold).foregroundStyle(.cyan)
                    .frame(height: NotchPeek.connectHeight).contentShape(Rectangle())
            }
            .fixedSize()
            .accessibilityHint(line)
            Spacer(minLength: 0)
            Button { act(false) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.second)
                    .frame(width: 24, height: NotchPeek.connectHeight).contentShape(Rectangle())
            }
            .accessibilityLabel("Don’t show this again")
            .help("Don’t show this again")
        }
        .font(.system(size: 11, weight: .medium))
        .lineLimit(1)
        .buttonStyle(.plain)
    }
}

private struct StateCounts: View {
    let counts: ArraySlice<NotchPeek.Tally>

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ForEach(counts, id: \.status) { tally in
                    HStack(spacing: 4) {
                        Circle().fill(tally.status.color).frame(width: 6, height: 6)
                        Text(tally.label)
                    }
                }
            }
            .fixedSize()
            // For unusually large counts, keep the numbers and status dots on one line.
            HStack(spacing: 5) {
                ForEach(counts, id: \.status) { tally in
                    HStack(spacing: 2) {
                        Circle().fill(tally.status.color).frame(width: 5, height: 5)
                        Text("\(tally.count)")
                    }
                }
            }
            .minimumScaleFactor(0.75)
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .lineLimit(1)
    }
}
