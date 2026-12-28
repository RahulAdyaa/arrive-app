import AppKit
import SwiftUI
import HubCore

extension Activity {
    var effectiveEnd: Date { download?.endedAt ?? updatedAt }

    /// Chrome can report all bytes received before confirming a file is ready.
    var downloadDetail: String? {
        if source == DownloadInfo.localSource, state == .running { return progress == 1 ? "Finishing" : nil }
        guard source == DownloadInfo.source, state == .running else { return nil }
        if let download {
            if download.paused || download.interrupted { return "Resume in Chrome" }
        } else if title == "Download paused" || title == "Download interrupted" {
            return "Resume in Chrome" // Legacy helper without transfer metadata.
        }
        return progress == 1 ? "Finishing in Chrome" : nil
    }
}

extension DownloadInfo {
    /// "120 of 256 MB", "84.8 MB of 8.2 GB", or "120 MB so far" where nobody
    /// knows the whole.
    var size: String? {
        guard let received else { return nil }
        let known = total.map { max($0, 1) }
        guard known != nil || received > 0 else { return nil }
        let names = ["bytes", "KB", "MB", "GB", "TB"]
        var unit = 0, one = 1.0
        while unit < names.count - 1, Double(known ?? received) >= one * 1000 { one *= 1000; unit += 1 }
        func number(_ bytes: Int64) -> String {
            let value = Double(bytes) / one
            // As the Finder does: KB have no decimals, and long numbers neither.
            return value.formatted(.number.precision(.fractionLength(0...(unit < 2 || value >= 100 ? 0 : 1)))
                .grouping(.never).locale(Locale(identifier: "en_US")))
        }
        guard let known else { return "\(number(received)) \(names[unit]) so far" }
        let here = min(received, known), whole = "\(number(known)) \(names[unit])"
        guard here > 0, Double(here) < one else { return "\(number(here)) of \(whole)" }
        // "0 of 8.2 GB" would stand still for minutes.
        while unit > 0, Double(here) < one { one /= 1000; unit -= 1 }
        return "\(number(here)) \(names[unit]) of \(whole)"
    }
}

enum JobStatus: Hashable {
    case running, succeeded, failed, cancelled, lost
    init(_ record: ActivityRecord) {
        if record.isLost { self = .lost; return }
        switch record.activity.state {
        case .running: self = .running
        case .succeeded: self = .succeeded
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        }
    }
    var color: Color {
        switch self {
        case .running: return Color.blue
        case .succeeded: return Color.green
        case .lost: return Color.orange
        case .failed: return Color.red
        case .cancelled: return Color.secondary
        }
    }
    var symbol: String {
        switch self {
        case .running: return "circle.dotted"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .lost: return "questionmark.circle"
        case .cancelled: return "minus.circle"
        }
    }
    var label: String {
        switch self {
        case .running: return "Running"
        case .succeeded: return "Ready"
        case .failed: return "Failed"
        case .lost: return "Updates lost"
        case .cancelled: return "Cancelled"
        }
    }
}

/// The notch and details panel announce the same job in the same order.
/// Omit the heartbeat timestamp until the job stops so idle rows stay equal.
struct JobPresentation: Identifiable, Equatable {
    let id: ActivityKey
    let title: String
    let runNumber: Int?
    let inGroup: Bool
    let canReveal: Bool
    /// "Open Terminal", or nil where a click shows Arrive's own panel.
    let opens: String?
    let downloadDetail: String?
    var isDownload = false
    /// The browser has said what the file is called.
    var isNamed = true
    /// Who writes the file, or runs the job.
    var appBundle: String?
    let speed: String?
    /// How much of a download is here. Not once it is all here.
    let size: String?
    let status: JobStatus
    let progress: Double?
    let eta: Date?
    let usualDuration: TimeInterval?
    let start: Date
    let end: Date?
    let missedEnd: Date?
    let stopwatch: StopwatchState?

    static func stopwatch(_ state: StopwatchState) -> Self { Self(stopwatch: state) }

    // A view identity only. No stopwatch activity is ever sent to HubCore.
    private init(stopwatch state: StopwatchState) {
        id = ActivityKey(source: "arrive.stopwatch", id: "stopwatch")
        title = "Stopwatch"
        runNumber = nil
        inGroup = false
        canReveal = false
        opens = nil
        downloadDetail = nil
        speed = nil
        size = nil
        status = .running
        progress = nil
        eta = nil
        usualDuration = nil
        start = .distantPast
        end = nil
        missedEnd = nil
        stopwatch = state
    }

    @MainActor init(_ record: ActivityRecord, model: HubModel) {
        let activity = record.activity
        id = activity.key
        let place = model.place(id)
        var name = model.title(for: activity)
        isDownload = activity.isDownload
        if case .app(let app)? = place { appBundle = app.bundle }
        if isDownload, name == "Download" {
            isNamed = false
            if case .app(let app)? = place { name += " from " + app.name }
        }
        title = name
        runNumber = model.runNumber(activity)
        inGroup = model.inGroup(id)
        canReveal = model.canReveal(activity)
        opens = place?.label
        status = JobStatus(record)
        downloadDetail = status == .running ? activity.downloadDetail : nil
        speed = status == .running && downloadDetail == nil ? model.browserDownloads.speed(id).map {
            ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) + "/s"
        } : nil
        size = status == .succeeded || activity.progress == 1 ? nil : activity.download?.size
        progress = id.isClock ? nil : activity.progress
        missedEnd = model.missedEnd(id)
        stopwatch = nil
        eta = status == .running ? activity.eta : nil
        usualDuration = status == .running && progress == nil && eta == nil ? model.usualDuration(for: id) : nil
        start = activity.startedAt
        end = status == .running ? nil : activity.effectiveEnd
    }

    /// A cancel and a lost connection look the same from outside the browser.
    var statusLabel: String {
        status == .cancelled && id.source == DownloadInfo.localSource ? "Stopped" : status.label
    }

    /// Derived only when a row is visible, using the panel's existing clock.
    struct Estimate {
        let usual: String
        let remaining: String?
        var message: String { remaining ?? "Taking longer than usual" }
        var subtitle: String { remaining == nil ? message : usual }

        init(duration: TimeInterval, elapsed: TimeInterval) {
            usual = "Usually \(Self.approximate(duration))"
            let left = duration - max(0, elapsed)
            remaining = left > 0 ? "About \(Self.approximate(left)) left" : nil
        }

        private static func approximate(_ seconds: TimeInterval) -> String {
            let rounded = max(1, min(1e12, seconds.rounded()))
            if rounded < 60 { return "\(Int(rounded)) sec" }
            if rounded < 3600 { return "\(Int((rounded / 60).rounded())) min" }
            return duration(rounded)
        }
    }

    func estimate(at now: Date) -> Estimate? {
        usualDuration.map { Estimate(duration: $0, elapsed: now.timeIntervalSince(start)) }
    }

    func progress(at now: Date) -> Double? {
        guard id.source == "arrive.timer", let eta, eta > start else { return progress }
        return max(0, min(1, now.timeIntervalSince(start) / eta.timeIntervalSince(start)))
    }

    func value(at now: Date) -> String {
        if let stopwatch { return ClockText.digits(stopwatch.elapsed(at: now)) }
        if let missedEnd { return "Missed at \(ClockText.time(missedEnd))" }
        if let eta, id.isClock {
            return id.source == "arrive.alarm" ? ClockText.time(eta) : ClockText.digits(ceil(eta.timeIntervalSince(now)))
        }
        guard status == .running else { return statusLabel }
        if let eta, eta > now {
            let seconds = eta.timeIntervalSince(now)
            if seconds < 60 { return "~\(Int(ceil(seconds)))s left" }
            if seconds < 3600 { return "~\(Int((seconds / 60).rounded()))m left" }
            return "~\(duration(seconds)) left"
        }
        if let progress { return "\(Int(progress * 100))%" }
        if let estimate = estimate(at: now) { return estimate.message }
        return duration(now.timeIntervalSince(start))
    }

    /// The end of a row in the panel.
    func trailing(at now: Date, detailed: Bool = false) -> String {
        if id.isClock { return value(at: now) }
        if status == .succeeded, detailed, let end { return duration(end.timeIntervalSince(start)) }
        if status == .lost { return "Lost" }
        guard let size else { return downloadDetail ?? value(at: now) }
        let left = status == .running && downloadDetail == nil && eta.map { $0 > now } == true ? value(at: now) : nil
        let first = status != .running ? statusLabel : downloadDetail ?? progress.map { "\(Int($0 * 100))%" }
        return [first, size, left].compactMap { $0 }.joined(separator: " · ")
    }

    private var spokenName: String {
        guard let runNumber else { return title }
        return "\(title), Run \(runNumber)"
    }

    var viewLogLabel: String { "View log for \(spokenName)" }
    var revealLabel: String { "Reveal \(spokenName) in Finder" }

    func spokenLabel(at now: Date) -> String {
        var parts = [spokenName]
        if inGroup { parts.append("In wait group") }
        parts.append(contentsOf: detailParts(at: now))
        return parts.joined(separator: ", ")
    }

    func detailParts(at now: Date) -> [String] {
        if let stopwatch { return [stopwatch.isRunning ? "Running" : "Paused", value(at: now)] }
        if id.isClock {
            if missedEnd != nil { return [value(at: now)] }
            let kind = id.source == "arrive.alarm" ? "Alarm" : "Timer"
            return [kind, value(at: now)]
        }
        var parts = [downloadDetail ?? statusLabel]
        if let progress, status == .running || status == .lost {
            parts.append("\(Int(progress * 100))%" + (status == .lost ? " last seen" : ""))
        }
        if let size { parts.append(size) }
        if let eta, eta > now {
            parts.append("~\(duration(eta.timeIntervalSince(now))) left")
        } else if let estimate = estimate(at: now) {
            parts.append(estimate.usual)
            parts.append(estimate.message)
        } else if status != .lost {
            parts.append(duration((end ?? now).timeIntervalSince(start)))
        }
        if let speed { parts.append(speed) }
        if downloadDetail == nil, let label = id.sourceLabel { parts.append(label) }
        return parts
    }
}

extension WaitGroup {
    var status: JobStatus {
        if hasFailure { return .failed }
        if hasLost { return .lost }
        if hasCancellation { return .cancelled }
        return isReady ? .succeeded : .running
    }
    var headline: String {
        switch status {
        case .failed: return agentStates.isEmpty ? "A job failed" : "Group failed"
        case .lost: return "Updates lost"
        case .cancelled: return agentStates.isEmpty ? "A job was cancelled" : "Group incomplete"
        case .succeeded: return members.count == 2 ? "Both ready" : "All ready"
        case .running: return "\(readyCount) of \(members.count) ready"
        }
    }
}

/// The same priority order and accessible label feed the status item and notch.
struct Summary: Equatable {
    let status: JobStatus?
    let count: String
    private let headline: String
    let fraction: Double?
    let waitingCount: Int
    /// Agents at work, while none of them needs somebody.
    let work: WorkSign?

    var label: String {
        guard let work else { return headline }
        return headline == Self.nothing ? work.label : headline + ", " + work.label
    }
    private static let nothing = "No jobs running"

    @MainActor init(_ model: HubModel) {
        let agents = model.agents.rows
        waitingCount = agents.filter { $0.state == .waiting }.count
        work = WorkSign(agents)
        if waitingCount > 0 {
            status = nil
            count = String(waitingCount)
            headline = waitingCount == 1 ? "1 agent needs you" : "\(waitingCount) agents need you"
            fraction = nil
            return
        }
        let records = model.visible.filter { !$0.activity.key.isClock }
        let running = records.filter { JobStatus($0) == .running }
        let failed = records.filter { $0.activity.state == .failed }.count
        let lost = records.filter(\.isLost).count
        if model.problem != nil {
            (status, count, headline, fraction) = (.failed, "!", "Receiver unavailable", nil)
        } else if failed > 0 || lost > 0 {
            status = failed > 0 ? .failed : .lost
            count = String(failed > 0 ? failed : lost)
            var parts: [String] = []
            if failed > 0 { parts.append("\(failed) failed") }
            if lost > 0 { parts.append("\(lost) lost") }
            if let group = model.store.group {
                parts.append("\(group.readyCount) of \(group.members.count) ready in group")
            }
            headline = parts.joined(separator: ", ")
            fraction = nil
        } else if let group = model.store.group, !group.isReady || running.isEmpty {
            let total = group.members.count
            status = group.status
            count = "\(group.readyCount)/\(total)"
            fraction = Double(group.readyCount) / Double(total)
            if group.hasCancellation {
                headline = "\(group.headline), \(group.readyCount) of \(total) ready"
            } else if group.isReady && total > 2 {
                headline = "All \(total) ready"
            } else {
                headline = group.headline
            }
        } else if !running.isEmpty {
            status = .running
            count = String(running.count)
            fraction = running.count == 1 ? running.first?.activity.progress : nil
            headline = "\(count) running" + (fraction.map { ", \(Int($0 * 100))%" } ?? "")
        } else if let last = records.max(by: { $0.receivedAt < $1.receivedAt }) {
            // The badge counts only the outcome represented by its icon.
            let outcome = JobStatus(last)
            let matched = records.filter { JobStatus($0) == outcome }.count
            let other = records.count - matched
            status = outcome
            count = String(matched)
            fraction = nil
            let primary = "\(count) \(outcome.label.lowercased())"
            let secondary = outcome == .succeeded ? "cancelled" : "ready"
            headline = other == 0 ? primary : "\(primary), \(other) \(secondary)"
        } else {
            (status, count, headline, fraction) = (nil, "", Self.nothing, nil)
        }
    }
}

struct Checkpoint: View {
    let state: JobStatus
    let progress: Double?
    var pulse = true
    var symbol: String { state.symbol }

    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ZStack {
            if state == .running, let progress {
                Circle().stroke(state.color.opacity(0.22), lineWidth: 2)
                Circle().trim(from: 0, to: progress)
                    .stroke(state.color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduced ? nil : .smooth(duration: 0.32), value: progress)
            } else {
                Image(systemName: symbol)
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(state == .succeeded || state == .failed ? Color.white : state.color, state.color)
                    .contentTransition(reduced ? .opacity : .symbolEffect(.replace))
                    .symbolEffect(.pulse, options: .repeating, isActive: pulse && !reduced && state == .running)
            }
        }
        .frame(width: 16, height: 16)
        .animation(.smooth(duration: 0.24), value: state)
        .accessibilityHidden(true)
    }
}

/// SwiftUI owns the interactive rows. The hosting view moves and masks their
/// backing layer without asking SwiftUI to recompute this tree on each frame.
struct NotchButton: View {
    final class Content: ObservableObject {
        @Published var summary: Summary?
        @Published var placement: NotchPlacement?
        @Published var snapshot: NotchPeek? {
            didSet {
                guard isOpen, let old = oldValue?.agents, let new = snapshot?.agents,
                      zip(old, new).contains(where: { $0.id != $1.id }) else { return }
                moved = .now
            }
        }
        /// When another agent last took a place that was already on screen.
        var moved: ContinuousClock.Instant?
        /// A click that is on its way was meant for the agent before it.
        var agentsHold: Bool { moved.map { $0.duration(to: .now) < .milliseconds(500) } ?? false }
        var peek: NotchPeek? { isOpen ? snapshot : nil }
        @Published var isOpen = false
        var reduceMotion = false
        /// Chosen on opening. Nil keeps the open notch solid black.
        var look: GlassLook?
        @Published var settled = false
        @Published var displayDate = Date()
        /// When this hover opened, for the first position of a song.
        var opened = ContinuousClock.now
        var needsClock: Bool { settled && peek?.needsClock == true }
    }

    @ObservedObject var content: Content
    let onPress: () -> Void
    let onWait: () -> Void
    var onToggleAlerts: () -> Void = {}
    var onViewLog: (ActivityKey) -> Void = { _ in }
    var onReveal: (ActivityKey) -> Void = { _ in }
    var onOpen: (ActivityKey) -> Void = { _ in }
    var onSong: (SongPlayer, MusicCommand) -> Void = { _, _ in }
    var onOpenSong: (SongPlayer) -> Void = { _ in }
    var wave: OpenWave?
    var onNowPlayingOffer: (Bool) -> Void = { _ in }
    var onPlayback: () -> Void = {}
    var onSettings: (PlaybackHelp) -> Void = { _ in }
    var onAgent: (String) -> Void = { _ in }
    var onConnect: (Bool) -> Void = { _ in }

    var body: some View {
        if let summary = content.summary, let placement = content.placement {
            ZStack(alignment: .top) {
                Button(action: onPress) { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show Arrive, \(summary.label)")
                if let peek = content.snapshot {
                    let shape = placement.opened(for: peek.layout)
                    NotchPeekView(peek: peek, placement: shape, snapshotDate: content.displayDate,
                                  onPress: onPress, onWait: onWait,
                                  onToggleAlerts: onToggleAlerts, onViewLog: onViewLog, onReveal: onReveal, onOpen: onOpen,
                                  onSong: onSong, onOpenSong: onOpenSong, settled: content.settled, opened: content.opened, wave: wave,
                                  onNowPlayingOffer: onNowPlayingOffer, onPlayback: onPlayback,
                                  onSettings: onSettings, onAgent: onAgent, onConnect: onConnect)
                        .frame(width: shape.platformWidth, height: placement.frame.height + peek.height)
                        .offset(x: placement.frame.midX - placement.windowFrame.midX)
                        .environment(\.glass, content.look)
                        .transition(.identity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Share one snapshot across all rows and freeze it during motion.
            // Cancelling this task leaves the last visible time in place.
            .task(id: content.needsClock) {
                guard content.needsClock else { return }
                // Opening already took a reading. Wait for its next second
                // instead of invalidating the rows at spring completion.
                while !Task.isCancelled && content.needsClock {
                    let remaining = ClockText.nextSecond
                    do { try await Task.sleep(for: .seconds(remaining)) }
                    catch { return }
                    guard !Task.isCancelled, content.needsClock else { return }
                    content.displayDate = .now
                }
            }
            .accessibilityHidden(!content.isOpen)
            .environment(\.colorScheme, .dark)
        }
    }
}

func duration(_ interval: TimeInterval) -> String {
    let seconds = Int(min(max(0, interval), 1e12))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
    return "\(seconds / 3600)h \(seconds / 60 % 60)m"
}
