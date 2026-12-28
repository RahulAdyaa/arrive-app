import SwiftUI

/// Both the quick timer and the + menu offer the same presets.
struct TimerPresets: View {
    let model: HubModel
    let custom: () -> Void

    var body: some View {
        ForEach(ClockEntry.presets, id: \.self) { minutes in
            Button("\(minutes) min") {
                do {
                    try ClockEntry.startTimer(seconds: minutes * 60, label: "", model: model)
                } catch {
                    model.showNotice(error.localizedDescription)
                }
            }
        }
        Divider()
        Button("Custom Timer…", action: custom)
    }
}

struct PanelClockShortcuts: View {
    @ObservedObject var model: HubModel
    let width: CGFloat
    let open: (ClockEntry) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private let spacing: CGFloat = 6
    private var tileWidth: CGFloat { floor((width - 2 * spacing) / 3) }

    var body: some View {
        let rows = typeSize.isAccessibilitySize
        let layout = rows ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: spacing))
        let clocksDisabled = model.clockCount >= ClockEngine.limit || model.problem != nil
        layout {
            Menu {
                TimerPresets(model: model) { open(.timer) }
            } label: {
                label("Timer", symbol: "timer", row: rows)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .disabled(clocksDisabled)
            .accessibilityLabel("Timer")
            .accessibilityHint("Choose a preset or enter a duration")
            Button { open(.alarm) } label: {
                label("Alarm", symbol: "alarm", row: rows)
            }
            .disabled(clocksDisabled)
            .accessibilityLabel("Alarm")
            Button { model.startStopwatch() } label: {
                label("Stopwatch", symbol: "stopwatch", row: rows)
            }
            .disabled(model.stopwatch != nil || model.problem != nil)
            .accessibilityLabel("Stopwatch")
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }

    private func label(_ name: String, symbol: String, row: Bool) -> some View {
        let layout = row ? AnyLayout(HStackLayout(spacing: 9)) : AnyLayout(VStackLayout(spacing: 4))
        return layout {
            Image(systemName: symbol)
                .font(.system(size: row ? 17 : 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(verbatim: name)
                .font(row ? .body.weight(.medium) : .system(size: 11, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, row ? 12 : 0)
        .frame(width: row ? width : tileWidth, alignment: row ? .leading : .center)
        .frame(minHeight: 44)
        .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
    }
}
