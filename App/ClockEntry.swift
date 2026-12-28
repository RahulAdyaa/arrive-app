import SwiftUI

enum ClockEntry: String, Identifiable {
    case timer, alarm
    var id: String { rawValue }

    static let presets = [5, 10, 25]

    @MainActor static func startTimer(seconds: Int, label: String, model: HubModel) throws {
        try model.startTimer(seconds: seconds, label: label)
    }

    static func label(_ input: String) -> String {
        String(input.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(40))
    }

    /// Empty components count as zero. Never silently round an invalid duration.
    static func seconds(hours: String, minutes: String, seconds: String) -> Int? {
        func number(_ value: String) -> Int? {
            // Also digits of other scripts, which Int alone refuses.
            let digits = value.compactMap(\.wholeNumberValue).filter { $0 < 10 }
            guard digits.count == value.count else { return nil }
            return value.isEmpty ? 0 : Int(digits.map(String.init).joined())
        }
        guard let h = number(hours), let m = number(minutes), let s = number(seconds),
              h <= (Int.max - 3599) / 3600, m < 60, s < 60 else { return nil }
        let total = h * 3600 + m * 60 + s
        return total > 0 ? total : nil
    }
}

struct ClockEntrySheet: View {
    let entry: ClockEntry
    let model: HubModel
    @Environment(\.dismiss) private var dismiss
    @State private var hours = ""
    @State private var minutes = "10"
    @State private var seconds = ""
    @State private var alarm = Date().addingTimeInterval(3600)
    @State private var label = ""
    @State private var problem: String?

    private var duration: Int? {
        ClockEntry.seconds(hours: hours, minutes: minutes, seconds: seconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: entry.rawValue).foregroundStyle(.orange)
                Text(entry == .timer ? "Custom Timer" : "Alarm")
            }
            .font(.title2.weight(.semibold))
            if entry == .timer {
                HStack(spacing: 12) {
                    field("Hours", $hours)
                    field("Minutes", $minutes)
                    field("Seconds", $seconds)
                }
            } else {
                DatePicker("Ring at", selection: $alarm, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.field)
                    .controlSize(.large)
            }
            TextField("Label (optional)", text: Binding(
                get: { label }, set: { label = ClockEntry.label($0) }
            ))
            .accessibilityHint("Up to 40 characters")
            .controlSize(.large)
            if entry == .alarm {
                Text("Rings only while your Mac is awake and Arrive is open.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(entry == .timer ? "Start Timer" : "Set Alarm", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(entry == .timer && duration == nil)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func field(_ title: String, _ value: Binding<String>) -> some View {
        VStack(spacing: 4) {
            TextField("00", text: value)
                .multilineTextAlignment(.center)
                .font(.title2.monospacedDigit())
                .controlSize(.large)
                .accessibilityLabel(title)
            Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    private func submit() {
        do {
            switch entry {
            case .timer:
                guard let duration else { return }
                try ClockEntry.startTimer(seconds: duration, label: label, model: model)
            case .alarm:
                let calendar = Calendar.current
                try model.startAlarm(hour: calendar.component(.hour, from: alarm),
                                     minute: calendar.component(.minute, from: alarm), label: label)
            }
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
