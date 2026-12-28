import ArriveIPC
import Foundation
import SwiftUI

struct AgentUsageRow: Identifiable, Equatable {
    let provider: AgentProvider
    let fiveHour: UsageWindow?
    let weekly: UsageWindow?
    let received: Date

    var id: AgentProvider { provider }
    let primary: UsageWindow

    init?(_ provider: AgentProvider, sample: UsageSnapshot, received: Date, now: Date) {
        self.provider = provider
        self.received = received
        fiveHour = sample.fiveHour.flatMap { $0.resetsAt > now ? $0 : nil }
        weekly = sample.weekly.flatMap { $0.resetsAt > now && $0.usedPercent > 70 ? $0 : nil }
        guard let first = fiveHour ?? weekly else { return nil }
        primary = first
    }

    static func percent(_ window: UsageWindow) -> String {
        window.usedPercent.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    private func parts(_ window: UsageWindow) -> (headline: String, reset: String) {
        let isWeek = window == weekly
        let time = isWeek ? window.resetsAt.formatted(.dateTime.weekday().hour().minute()) :
            window.resetsAt.formatted(.dateTime.hour().minute())
        return (provider.displayName + (isWeek ? " week " : " ") + Self.percent(window), "resets " + time)
    }

    var headline: String { parts(primary).headline }
    var reset: String { parts(primary).reset }

    /// Hover has room for one figure: the week once it is nearly used up.
    var hoverParts: (headline: String, reset: String) {
        parts(weekly.flatMap { $0.usedPercent > 90 ? $0 : nil } ?? primary)
    }
    var hoverLine: String { hoverParts.headline + " · " + hoverParts.reset }

    var detail: String {
        var parts = [String]()
        if let weekly, fiveHour != nil {
            parts.append("Week " + Self.percent(weekly))
            parts.append("resets " + weekly.resetsAt.formatted(.dateTime.weekday().hour().minute()))
        }
        if provider == .claude {
            parts.append("as of " + received.formatted(.dateTime.weekday().hour().minute()))
        }
        return parts.joined(separator: " · ")
    }
}

/// Two quiet columns beside each other on hover. The full panel can wrap
/// the same information without shrinking the labels at larger text sizes.
struct UsageStrip: View {
    let rows: [AgentUsageRow]
    var compact = false

    var body: some View {
        if compact {
            HStack(spacing: 10) {
                ForEach(rows) { row in
                    title(row.hoverParts)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.84)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.72))
            .padding(.horizontal, 7)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 1) {
                        title((row.headline, row.reset))
                        if !row.detail.isEmpty { Text(verbatim: row.detail).foregroundStyle(.second) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.callout.monospacedDigit())
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
        }
    }

    private func title(_ line: (headline: String, reset: String)) -> some View {
        Text(verbatim: line.headline).fontWeight(.semibold) +
            Text(verbatim: " · " + line.reset)
    }
}

/// Holds only the last reading and one warning per reset window. No account
/// identifiers, percentages, timestamps or agent activity go into defaults.
@MainActor
final class AgentUsage {
    enum Surface { case hover, details }
    private struct Sample: Equatable {
        let value: UsageSnapshot
        let received: Date
    }

    private var samples = [AgentProvider: Sample]()
    private var announced = [AgentProvider: [Bool: Date]]()
    private var visible = Set<Surface>()
    private var working = false
    private var asleep = false
    private var stopped = false
    private var request: Task<Void, Never>?
    private var alarm: Task<Void, Never>?
    private var generation = 0
    private var nextRead: TimeInterval = -.infinity
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private let read: @Sendable () async -> UsageSnapshot?
    private(set) var enabled = Set<AgentProvider>()
    /// Who has sent any reading, even one too low to show.
    private(set) var reported = Set<AgentProvider>()
    var onChange: (() -> Void)?
    var onWarning: ((NotchEvent) -> Void)?

    init(now: @escaping () -> Date = { .now },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         read: @escaping @Sendable () async -> UsageSnapshot? = { await CodexLimits.read() }) {
        self.now = now
        self.uptime = uptime
        self.read = read
    }

    var rows: [AgentUsageRow] {
        let time = now()
        return [AgentProvider.codex, .claude].compactMap { provider in
            guard let sample = samples[provider],
                  provider != .codex || time.timeIntervalSince(sample.received) < 300 else { return nil }
            return AgentUsageRow(provider, sample: sample.value, received: sample.received, now: time)
        }
    }

    func configure(_ providers: Set<AgentProvider>) {
        guard enabled != providers, !stopped else { return }
        enabled = providers
        samples = samples.filter { providers.contains($0.key) }
        announced = announced.filter { providers.contains($0.key) }
        reported.formIntersection(providers)
        schedule()
        onChange?()
    }

    func setVisible(_ surface: Surface, _ shown: Bool) {
        guard visible.contains(surface) != shown else { return }
        if shown { visible.insert(surface) } else { visible.remove(surface) }
        schedule()
    }

    func setWorking(_ value: Bool) {
        guard working != value else { return }
        working = value
        schedule()
    }

    func setAsleep(_ value: Bool) {
        asleep = value
        tick()
    }

    func stop() {
        stopped = true
        cancelRequest()
        alarm?.cancel()
        alarm = nil
        samples.removeAll()
        announced.removeAll()
    }

    deinit { alarm?.cancel(); request?.cancel() }

    private func cancelRequest() {
        generation += 1
        request?.cancel()
        request = nil
    }

    private var canRead: Bool {
        !stopped && !asleep && enabled.contains(.codex) && (!visible.isEmpty || working)
    }

    // Wake once at the next reset or eligible poll. No idle heartbeat.
    private func schedule() {
        alarm?.cancel()
        alarm = nil
        if !canRead { cancelRequest() }
        guard !asleep, !stopped else { return }
        let time = now()
        var delay = samples.values.flatMap { [$0.value.fiveHour, $0.value.weekly] }
            .compactMap { $0?.resetsAt.timeIntervalSince(time) }.filter { $0 > 0 }.min()
        if let codex = samples[.codex] {
            let expiry = codex.received.addingTimeInterval(300).timeIntervalSince(time)
            if expiry > 0 { delay = min(delay ?? expiry, expiry) }
        }
        if canRead, request == nil {
            let wait = nextRead - uptime()
            if wait <= 0 {
                nextRead = uptime() + 300
                let version = generation
                request = Task { [weak self, read] in
                    guard !Task.isCancelled else { return }
                    let result = await read()
                    guard let self, !Task.isCancelled, self.generation == version, self.canRead else { return }
                    self.request = nil
                    self.receive(.codex, result)
                }
            } else {
                delay = min(delay ?? wait, wait)
            }
        }
        if let delay {
            alarm = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.tick()
            }
        }
    }

    func tick() {
        let time = now()
        let before = samples
        samples = samples.compactMapValues { sample in
            guard let live = sample.value.current(at: time) else { return nil }
            return Sample(value: live, received: sample.received)
        }
        if let codex = samples[.codex], time.timeIntervalSince(codex.received) >= 300 {
            samples[.codex] = nil
        }
        schedule()
        if before != samples { onChange?() }
    }

    func receive(_ provider: AgentProvider, _ incoming: UsageSnapshot?) {
        guard !stopped, enabled.contains(provider) else { return }
        let time = now()
        let snapshot = incoming?.current(at: time)
        samples[provider] = snapshot.map { Sample(value: $0, received: time) }
        if snapshot != nil { reported.insert(provider) }
        schedule()
        onChange?()
        guard let snapshot, !asleep else { return }
        var warning: NotchEvent?
        for (weekly, value) in [(false, snapshot.fiveHour), (true, snapshot.weekly)] {
            guard let value, value.usedPercent > 90,
                  (announced[provider]?[weekly] ?? .distantPast) <= time else { continue }
            announced[provider, default: [:]][weekly] = value.resetsAt
            // If both cross in the same report, emit just the short-window warning.
            if warning == nil { warning = NotchEvent(usage: value, provider: provider, weekly: weekly) }
        }
        if let warning { onWarning?(warning) }
    }

    func stillCurrent(_ event: NotchEvent) -> Bool {
        guard let provider = event.provider, let sample = samples[provider],
              provider != .codex || now().timeIntervalSince(sample.received) < 300,
              let window = event.weekly ? sample.value.weekly : sample.value.fiveHour else { return false }
        return event.usageReset == window.resetsAt && window.resetsAt > now() && window.usedPercent > 90
    }
}
