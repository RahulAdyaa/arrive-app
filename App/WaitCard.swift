import SwiftUI

struct WaitCard: View {
    let peek: NotchPeek
    let onPress: () -> Void
    let onWait: () -> Void
    let onToggle: () -> Void

    var body: some View {
        if let group = peek.group {
            VStack(spacing: spacing) {
                Button(action: onPress) {
                    WaitRing(total: group.total, ready: group.ready, diameter: ringSize)
                }
                .accessibilityLabel("\(group.label), \(group.status.label)")
                if group.isSettled {
                    action("Show Details", symbol: "chevron.right", tint: group.status.color, perform: onPress)
                } else {
                    let title = group.total == 2 ? "Alert when both finish" : "Alert when all finish"
                    action(title, symbol: group.alertsOn ? "bell.fill" : "bell.slash",
                           tint: group.alertsOn ? .orange : .secondary, perform: onToggle)
                        .accessibilityValue(group.alertsOn ? "On" : "Off")
                        .help("Toggle the finish alert for this group only")
                }
            }
        } else if let title = peek.waitTitle {
            VStack(spacing: spacing) {
                Button(action: onPress) {
                    WaitRing(total: peek.selected, ready: nil, diameter: ringSize)
                }
                .accessibilityLabel("\(peek.selected) selected jobs")
                action(title, symbol: "link", tint: .blue, perform: onWait)
            }
        } else {
            Button(action: onPress) {
                VStack(spacing: 6) {
                    Image(systemName: "link").font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.second)
                    Text("Wait for All").font(.system(size: 12, weight: .semibold))
                    Text(peek.running >= 2 ? "Select at least two jobs" :
                            (peek.running == 1 ? "Start another job to group them" : "Group two or more jobs"))
                        .font(.system(size: 10)).foregroundStyle(.second)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
        }
    }

    private var ringSize: CGFloat { min(60, max(44, peek.cardHeight - 40)) }
    private var spacing: CGFloat { peek.cardHeight >= 118 ? 10 : 6 }

    private func action(_ title: String, symbol: String, tint: Color, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 5) {
                Image(systemName: symbol).imageScale(.small)
                Text(title).lineLimit(1).minimumScaleFactor(0.82)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 11)
            .frame(height: 24)
            .modifier(TintedPill(tint: tint))
            .contentShape(Capsule())
        }
        .padding(.horizontal, 6)
    }
}

private struct WaitRing: View {
    let total: Int
    let ready: Int?
    let diameter: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ZStack {
            // Segments have room for rounded ends. Use one continuous ring
            // when individual members would be narrower than the stroke.
            if ready == nil {
                Circle().strokeBorder(.white.opacity(0.32),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 5]))
            } else if total <= 20, let ready {
                let step = 1 / CGFloat(max(1, total))
                ForEach(0..<total, id: \.self) { i in
                    arc(from: CGFloat(i) * step + 0.017, to: CGFloat(i + 1) * step - 0.017,
                        color: i < ready ? .green : .white.opacity(0.19))
                }
            } else {
                arc(from: 0, to: 1, color: .white.opacity(0.19))
                if let ready, ready > 0 {
                    arc(from: 0, to: CGFloat(ready) / CGFloat(total), color: .green)
                }
            }
            VStack(spacing: 0) {
                Text(ready.map { "\($0)/\(total)" } ?? "\(total)")
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .contentTransition(reduced ? .opacity : .numericText())
                    .lineLimit(1).minimumScaleFactor(0.55)
                Text(ready == nil ? "jobs" : "ready")
                    .font(.system(size: 9))
                    .foregroundStyle(.second)
            }
            .frame(width: min(46, diameter - 10))
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .animation(reduced ? nil : .smooth(duration: 0.25), value: ready)
    }

    private func arc(from: CGFloat, to: CGFloat, color: Color) -> some View {
        Circle().inset(by: 2.25).trim(from: from, to: to)
            .stroke(color, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }
}
