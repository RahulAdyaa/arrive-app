import SwiftUI

/// The plane advances only when another member of the group succeeds.
struct FlightPath: View, Animatable {
    var progress: CGFloat
    let tint: Color
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 22)
            let t = min(1, max(0, progress))
            let y = geo.size.height * 0.5
            let center = CGPoint(x: 10 + width * t, y: y + 4 * cos(t * .pi))
            let route = Path { line in
                line.move(to: CGPoint(x: 10, y: y + 4))
                line.addCurve(to: CGPoint(x: 10 + width, y: y - 4),
                              control1: CGPoint(x: 10 + width * 0.43, y: y + 4),
                              control2: CGPoint(x: 10 + width * 0.57, y: y - 4))
            }
            ZStack {
                route.stroke(.secondary.opacity(0.50), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 5]))
                route.trimmedPath(from: 0, to: t)
                    .stroke(LinearGradient(colors: [tint.opacity(0.36), tint],
                                           startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round))
                ForEach([0, 1], id: \.self) { i in
                    Circle().fill(i == 0 ? tint : Color.secondary.opacity(0.65))
                        .frame(width: 5, height: 5)
                        .position(x: 10 + width * CGFloat(i), y: y + (i == 0 ? 4 : -4))
                }
                Image(systemName: "paperplane.fill")
                    .font(.title3.weight(.semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
                    .rotationEffect(.degrees(25 - 12 * sin(Double(t) * Double.pi)))
                    .position(center)
            }
        }
        .accessibilityHidden(true)
    }
}

struct FlightTrack: View {
    let ready: Int
    let total: Int
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        FlightPath(progress: CGFloat(ready) / CGFloat(max(1, total)), tint: tint)
            .animation(reduced ? nil : .smooth(duration: 0.54), value: ready)
    }
}

/// Dense rows can put timing below the command. VoiceOver always gets the full label.
struct FlightRow: View {
    let row: JobPresentation
    var detailed = false
    /// The hover panel shares a clock. Only the details list owns live rows.
    var snapshotDate: Date?
    static let sourceWidth: CGFloat = 42
    @Environment(\.dynamicTypeSize) private var typeSize
    private var large: Bool { detailed && typeSize.isAccessibilitySize }
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        if row.status == .running && snapshotDate == nil {
            // The details presenter supplies a frozen date through both transitions.
            // Start at the previous whole second so visible rows tick together.
            TimelineView(.periodic(from: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)),
                                   by: 1)) { clock in
                line(at: clock.date)
            }
        } else {
            line(at: row.end ?? snapshotDate ?? .now)
        }
    }

    private func line(at now: Date) -> some View {
        HStack(spacing: 8) {
            if let symbol = row.id.clockSymbol {
                Image(systemName: symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 20, height: 20)
                    .background {
                        if let progress = row.progress(at: now), row.status == .running {
                            Circle().trim(from: 0, to: progress).stroke(.orange, lineWidth: 1.5)
                                .rotationEffect(.degrees(-90)).padding(-1)
                        }
                    }
            } else {
                Checkpoint(state: row.status, progress: row.progress, pulse: detailed)
            }
            ViewThatFits(in: .horizontal) {
                if !large {
                    HStack(spacing: 8) {
                        name.fixedSize()
                        source
                        Spacer(minLength: 0)
                        timing(at: now).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    name
                    HStack(spacing: 4) {
                        source
                        timing(at: now)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .help(row.spokenLabel(at: now))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spokenLabel(at: now))
        .accessibilityAddTraits(.isStaticText)
    }

    private var name: some View {
        HStack(spacing: 4) {
            Text(row.title).font(large ? .title3.weight(.medium) : .body.weight(.medium))
                .lineLimit(1).truncationMode(.middle)
            if let number = row.runNumber {
                Text("#\(number)").font(.footnote.monospacedDigit())
                    .foregroundStyle(.second).fixedSize()
            }
        }
    }

    @ViewBuilder private var source: some View {
        if !row.id.isClock, let source = row.id.sourceLabel {
            Text(source).font(.footnote).lineLimit(1)
                .foregroundStyle(.second).frame(maxWidth: Self.sourceWidth, alignment: .leading)
        }
    }

    private func timing(at now: Date) -> some View {
        let value = trailing(at: now)
        return Text(value)
            .font(large ? .body.monospacedDigit() : .subheadline.monospacedDigit())
            .foregroundStyle(.second)
            .contentTransition(reduced ? .opacity : .numericText())
            .animation(detailed ? .smooth(duration: 0.22) : nil, value: value)
            .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
    }

    private func trailing(at now: Date) -> String {
        if row.id.isClock { return row.value(at: now) }
        if row.status == .succeeded, detailed, let end = row.end { return duration(end.timeIntervalSince(row.start)) }
        if row.status == .lost { return "Lost" }
        if let detail = row.downloadDetail { return detail }
        return row.value(at: now)
    }
}
