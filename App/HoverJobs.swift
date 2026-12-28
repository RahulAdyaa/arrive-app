import SwiftUI
import HubCore

private struct FillsRow: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(maxHeight: .infinity).contentShape(Rectangle())
    }
}

struct HoverJobs: View {
    let peek: NotchPeek
    let now: Date
    let onPress: () -> Void
    let onViewLog: (ActivityKey) -> Void
    var onReveal: (ActivityKey) -> Void = { _ in }
    var onOpen: (ActivityKey) -> Void = { _ in }
    @Environment(\.displayScale) private var scale
    @Environment(\.glass) private var glass

    var body: some View {
        if peek.rows.isEmpty {
            Button(action: onPress) {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 18)).foregroundStyle(.second)
                    Text("No jobs yet").font(.system(size: 12, weight: .medium))
                    Text("Run a command with arrivectl run").font(.system(size: 10))
                        .foregroundStyle(.second)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
        } else {
            let footerHeight: CGFloat = peek.layout.more ? 15 : 0
            let lineHeight = peek.layout.music == .none
                ? (peek.cardHeight - 4 - footerHeight) / CGFloat(peek.rows.count) : 38
            VStack(spacing: 0) {
                ForEach(peek.rows) { row in
                    job(row)
                        .frame(height: lineHeight)
                        .overlay(alignment: .bottom) {
                            if row.id != peek.rows.last?.id {
                                Rectangle().fill(.white.opacity(0.14))
                                    .frame(height: 1 / scale)
                                    .padding(.leading, 22)
                                    .allowsHitTesting(false)
                            }
                        }
                }
                if peek.layout.more && peek.more > 0 {
                    Button(action: onPress) {
                        Text("\(peek.more) more in Arrive")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.second)
                            .lineLimit(1)
                            .padding(.leading, 22)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: footerHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityHint("Show all jobs")
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func job(_ row: JobPresentation) -> some View {
        let log = peek.logKeys.contains(row.id)
        return HStack(spacing: 6) {
            Button { if row.opens == nil { onPress() } else { onOpen(row.id) } } label: {
                if row.showsBar { DownloadRow(row: row, now: now) } else { HStack(spacing: 8) {
                    HoverMark(row: row)
                        .frame(width: 14, height: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(verbatim: row.title)
                                .font(.system(size: 12, weight: .semibold))
                                .truncationMode(.middle)
                            if let number = row.runNumber {
                                Text("#\(number)").font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.second).fixedSize()
                            }
                        }
                        Text(verbatim: Self.subtitle(row, at: now))
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(.second)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !log && !row.canReveal {
                        if row.status == .succeeded && !row.id.isClock {
                            pill("Show", tint: .green, width: 44)
                        } else {
                            Text(verbatim: Self.trailing(row, at: now))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(row.id.isClock ? AnyShapeStyle(.orange) : row.status == .running ? AnyShapeStyle(.primary)
                                                 : AnyShapeStyle(glass.text(row.status.color, .dark)))
                                .fixedSize()
                        }
                    }
                } }
            }
            .buttonStyle(FillsRow())
            .accessibilityLabel(row.spokenLabel(at: now))
            .accessibilityHint(row.opens ?? "Show details")
            .help(row.opens ?? "")
            if row.canReveal {
                Button { onReveal(row.id) } label: {
                    pill("Reveal", tint: .green, width: 52)
                }
                .accessibilityLabel(row.revealLabel)
                .help("Reveal in Finder")
            } else if log {
                Button { onViewLog(row.id) } label: {
                    pill("View Log", tint: .red, width: 62)
                }
                .accessibilityLabel(row.viewLogLabel)
            }
        }
        .highlights(row.opens != nil, radius: 7, reach: CGSize(width: 6, height: -1))
    }

    static func subtitle(_ row: JobPresentation, at now: Date) -> String {
        if let watch = row.stopwatch { return watch.isRunning ? "Running" : "Paused" }
        if let symbol = row.id.clockSymbol {
            let kind = symbol == "alarm" ? "Alarm" : "Timer"
            if row.status == .cancelled { return row.value(at: now) }
            return row.inGroup ? "\(kind) · In wait group" : kind
        }
        let elapsed = duration((row.end ?? now).timeIntervalSince(row.start))
        switch row.status {
        case .succeeded: return "Finished in \(elapsed)"
        case .failed: return ["Failed after \(elapsed)", row.size].compactMap { $0 }.joined(separator: " · ")
        case .cancelled: return ["Stopped after \(elapsed)", row.size].compactMap { $0 }.joined(separator: " · ")
        case .lost: return row.progress.map { "\(Int($0 * 100))% last seen" } ?? "Updates lost"
        case .running:
            if let detail = row.downloadDetail { return [detail, row.size].compactMap { $0 }.joined(separator: " · ") }
            if let eta = row.eta, eta > now { return [row.size, row.value(at: now), row.speed].compactMap { $0 }.joined(separator: " · ") }
            if let size = row.size { return [size, row.speed].compactMap { $0 }.joined(separator: " · ") }
            if row.progress != nil { return "Running for \(elapsed)" }
            if let estimate = row.estimate(at: now) { return estimate.subtitle }
            if let source = row.id.sourceLabel { return "Running · \(source)" }
            return row.inGroup ? "In wait group" : "Running"
        }
    }

    static func trailing(_ row: JobPresentation, at now: Date) -> String {
        if row.id.isClock {
            switch row.status {
            case .running: return row.value(at: now)
            case .succeeded: return "Done"
            case .cancelled: return ""
            default: return row.statusLabel
            }
        }
        guard row.status == .running else { return row.status == .lost ? "Lost" : row.statusLabel }
        if let progress = row.progress { return "\(Int(progress * 100))%" }
        if let remaining = row.estimate(at: now)?.remaining { return remaining }
        return duration(now.timeIntervalSince(row.start))
    }

    private func pill(_ text: String, tint: Color, width: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .frame(width: width, height: 21)
            .modifier(TintedPill(tint: tint))
            .contentShape(Capsule())
    }
}

private struct HoverMark: View {
    let row: JobPresentation
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        if let symbol = row.id.clockSymbol {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.orange)
        } else {
            jobStatus
        }
    }

    @ViewBuilder private var jobStatus: some View {
        switch row.status {
        case .running:
            if let progress = row.progress {
                ZStack {
                    Circle().strokeBorder(.blue.opacity(0.24), lineWidth: 2)
                    Circle().inset(by: 1).trim(from: 0, to: progress)
                        .stroke(.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(reduced ? nil : .smooth(duration: 0.24), value: progress)
                }
            } else {
                Circle().fill(.blue).frame(width: 7, height: 7)
            }
        case .succeeded, .failed:
            Image(systemName: row.status == .succeeded ? "checkmark" : "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(row.status.color)
        case .cancelled, .lost:
            Image(systemName: row.status.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(row.status.color)
        }
    }
}
