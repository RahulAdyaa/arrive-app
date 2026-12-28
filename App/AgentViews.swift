import HubCore
import SwiftUI
import ArriveIPC

struct AgentBadge: View {
    static let amber = Color(red: 1, green: 0.71, blue: 0.25)
    let provider: AgentProvider
    var size: CGFloat = 24

    var body: some View {
        let look = provider.info.badge
        Group {
            switch look.mark {
            case .letters(let text): Text(text).font(.system(size: size * 0.50, weight: .bold, design: .rounded))
            case .symbol(let name): Image(systemName: name).font(.system(size: size * 0.58, weight: .bold))
            }
        }
        .foregroundStyle(look.dark ? .black : .white)
        .frame(width: size, height: size)
        .background(Color(red: look.red, green: look.green, blue: look.blue), in: RoundedRectangle(cornerRadius: size / 4))
        .accessibilityHidden(true)
    }
}

struct AgentLine: View {
    let row: AgentRow
    let now: Date
    var compact = false
    var grouped = false
    let open: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glass) private var glass
    @Environment(\.dynamicTypeSize) private var type
    private var large: Bool { type.isAccessibilitySize }
    private var waiting: Bool { row.state == .waiting }
    private var amber: Color { scheme == .dark ? AgentBadge.amber : Color(red: 0.55, green: 0.26, blue: 0) }
    private var elapsed: String { duration(row.elapsed ?? now.timeIntervalSince(row.since)) }
    var detail: String {
        let text = row.detail + (waiting && compact && !row.saysWhen ? " · waiting " + elapsed : "")
        guard compact, let app = row.opensOnly else { return row.caption(text) }
        // First, because the end of a long line is cut off.
        return "Opens \(app) · " + (app.hasPrefix(row.provider.displayName) ? row.status(text) : row.caption(text))
    }

    var description: String {
        "\(row.spokenName), \(waiting ? "Needs you, " : "")\(row.status(row.detail, separator: ", ")), \(elapsed)" +
            (grouped ? ", In wait group" : "") + (row.opensOnly.map { ", opens \($0), not this chat" } ?? "")
    }

    var body: some View {
        if row.canOpen || (compact && row.canAnswer) {
            Button { open(row.id) } label: { line }
                .buttonStyle(.plain)
                .highlights(radius: 10)
                .accessibilityLabel((compact && row.canAnswer ? "Answer " : "Open ") + description)
        } else {
            line.accessibilityElement(children: .ignore).accessibilityLabel(description)
        }
    }

    private var line: some View {
        HStack(spacing: compact ? 6 : 9) {
            AgentBadge(provider: row.provider, size: compact ? 21 : 24)
            VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                HStack(spacing: 4) {
                    Text(verbatim: row.name)
                        .font(large ? .headline : .system(size: compact ? 12 : 13, weight: .semibold))
                        .lineLimit(compact ? 1 : 2)
                    if grouped {
                        Image(systemName: "link").font(.caption).foregroundStyle(.second)
                            .accessibilityHidden(true)
                    }
                }
                Text(verbatim: detail)
                    .font(large ? .body : .system(size: compact ? 11 : 12))
                    .foregroundStyle(waiting ? AnyShapeStyle(amber) : row.state == .failed ? AnyShapeStyle(glass.text(.red, scheme)) : AnyShapeStyle(.second))
                    .lineLimit(compact ? 1 : 3)
                if !compact, let app = row.opensOnly {
                    Text(verbatim: "Opens \(app), not this chat").font(.caption).foregroundStyle(.second)
                }
                if waiting && !compact && !row.saysWhen {
                    Text("Waiting " + elapsed).font(.caption.monospacedDigit()).foregroundStyle(amber)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if waiting && row.canOpen && !compact {
                Image(systemName: "arrow.up.right").foregroundStyle(amber)
            } else if compact && (row.canAnswer || waiting && row.canOpen) {
                Text(row.canAnswer ? "Answer" : "Open")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 11)
                    .frame(height: 22)
                    .background(AgentBadge.amber, in: Capsule())
                    .fixedSize()
            } else if !waiting {
                if let steps = row.steps { StepRing(part: Double(steps.done) / Double(max(1, steps.total))) }
                Text(elapsed).font(.caption.monospacedDigit()).foregroundStyle(.second).fixedSize()
            }
        }
        .padding(.horizontal, compact ? 7 : 6)
        .frame(maxHeight: compact ? .infinity : nil)
        .padding(.vertical, compact ? 0 : 5)
        .background(waiting ? AgentBadge.amber.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

/// How much of its own list an agent has done. The row says the numbers.
struct StepRing: View {
    let part: Double

    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.18), lineWidth: 2)
            Circle().trim(from: 0, to: min(1, max(0, part)))
                .stroke(.primary.opacity(0.85), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 11, height: 11)
        .animation(.easeOut(duration: 0.3), value: part)
        .accessibilityHidden(true)
    }
}

/// The same snapshot clock drives all visible rows. Jobs have a compact
/// footer here. Their full controls remain in the clicked panel.
struct AgentPeek: View {
    let peek: NotchPeek
    let now: Date
    let open: (String) -> Void
    var openJob: (ActivityKey) -> Void = { _ in }
    let details: () -> Void
    let wait: () -> Void
    let toggleAlerts: () -> Void
    @Environment(\.glass) private var glass

    var body: some View {
        VStack(spacing: 2) {
            ForEach(peek.agents) { row in
                AgentLine(row: row, now: now, compact: true,
                          grouped: peek.group?.members.contains(row.groupKey) == true, open: open)
                    .frame(height: 41)
            }
            if peek.layout.download {
                Group {
                    if let row = peek.download {
                        Button { if row.opens == nil { details() } else { openJob(row.id) } } label: {
                            DownloadRow(row: row, now: now, besideAgents: true).padding(.horizontal, 7).frame(maxHeight: .infinity).contentShape(Rectangle())
                        }
                        .highlights(radius: 10)
                        .accessibilityHint(row.opens ?? "Show details").help(row.opens ?? "")
                    } else { Color.clear }
                }
                .frame(height: 41)
            }
            if peek.layout.usage {
                Button(action: details) { UsageStrip(rows: peek.usage, compact: true) }
                    .frame(height: NotchPeek.usageHeight)
            }
            if peek.layout.footer {
                HStack(spacing: 8) {
                    if peek.agentDetails {
                        Button(action: details) { summary }
                    } else {
                        Spacer(minLength: 0)
                    }
                    if let group = peek.group {
                        Button(action: details) {
                            Label(group.label, systemImage: group.status.symbol)
                                .foregroundStyle(glass.text(group.status.color, .dark))
                                .frame(height: 20)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("\(group.label), \(group.status.label)")
                        .fixedSize()
                        if !group.isSettled {
                            Button(action: toggleAlerts) {
                                Image(systemName: group.alertsOn ? "bell.fill" : "bell.slash")
                                    .foregroundStyle(group.alertsOn ? AnyShapeStyle(.orange) : AnyShapeStyle(.second))
                                    .frame(width: 26, height: 20).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Group finish alert")
                            .accessibilityValue(group.alertsOn ? "On" : "Off")
                            .help("Toggle the finish alert for this group only")
                        }
                    } else if let title = peek.waitTitle {
                        Button(action: wait) {
                            Label(title, systemImage: "link")
                                .fontWeight(.semibold)
                                .padding(.horizontal, 10)
                                .frame(height: 20)
                                .modifier(TintedPill(tint: .blue))
                                .contentShape(Capsule())
                        }
                        .fixedSize()
                    }
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 7)
                .frame(height: 20)
            }
            Spacer(minLength: 0)
        }
    }

    private var summary: some View {
        HStack(spacing: 8) {
            if let job = peek.rows.first {
                Label(job.title, systemImage: job.status.symbol)
                if peek.rows.count + peek.more > 1 {
                    Text("+\(peek.rows.count + peek.more - 1)").foregroundStyle(.second)
                }
            }
            Spacer(minLength: 0)
            if peek.extraAgents > 0 {
                Text("+\(peek.extraAgents) more").fixedSize().foregroundStyle(.second)
            }
            Image(systemName: "chevron.right").foregroundStyle(.second)
        }
        .frame(height: 20)
        .contentShape(Rectangle())
    }
}

struct AgentSettings: View {
    @ObservedObject var model: HubModel
    @StateObject private var finder: Finder
    @State private var all = false
    @Environment(\.dismiss) private var dismiss

    /// Looks once per window, not on every redraw.
    private final class Finder: ObservableObject {
        let found: [AgentProvider]
        init(_ found: [AgentProvider]) { self.found = found }
    }

    init(model: HubModel, found: @autoclosure @escaping () -> [AgentProvider] = AgentFinder.found()) {
        self.model = model
        _finder = StateObject(wrappedValue: Finder(found()))
    }

    /// What is on this Mac, and what is connected even if it is gone since.
    static func listed(found: [AgentProvider], enabled: Set<AgentProvider>, all: Bool = false) -> [AgentProvider] {
        AgentProvider.allCases.filter { all || found.contains($0) || enabled.contains($0) }
    }

    static func others(_ listed: [AgentProvider]) -> String? {
        let names = AgentProvider.allCases.filter { !listed.contains($0) }.map(\.displayName)
        return names.isEmpty ? nil : "Also works with " + names.formatted(.list(type: .and).locale(Locale(identifier: "en"))) +
            ". They appear here once they’re installed."
    }

    var body: some View {
        let hub = model.agents
        let listed = Self.listed(found: finder.found, enabled: hub.enabled, all: all)
        VStack(alignment: .leading, spacing: 15) {
            Text("See your agents here").font(.title2.bold())
            Text("Get a heads-up when an agent needs you. Connect adds local hooks and backs up that agent’s settings first.")
                .foregroundStyle(.second)
            if listed.isEmpty { Text("No agents found on this Mac.").foregroundStyle(.second) }
            // A long list must not push Done off a small screen.
            if listed.count > 5 {
                ScrollView { VStack(alignment: .leading, spacing: 15) { agents(listed, hub) } }.frame(height: 330)
            } else {
                agents(listed, hub)
            }
            if let others = Self.others(listed) {
                Text(others).font(.callout).foregroundStyle(.second).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle("Open Arrive at Login", isOn: Binding(get: { hub.loginEnabled }, set: hub.setLogin))
            Text("Titles can include the first line of your prompt. Arrive keeps them in memory. Turn off Show Agent Titles in the ⋯ menu to hide them.")
                .font(.callout).foregroundStyle(.second)
            if let issue = hub.issue { Text(issue).foregroundStyle(.red) }
            HStack {
                if listed.count < AgentProvider.allCases.count { Button("Show All Agents") { all = true } }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 432)
    }

    private func agents(_ listed: [AgentProvider], _ hub: AgentHub) -> some View {
        ForEach(listed, id: \.self) { provider in
            VStack(alignment: .leading, spacing: 8) {
                let connected = hub.enabled.contains(provider)
                HStack(spacing: 10) {
                    AgentBadge(provider: provider)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(provider.displayName).font(.headline)
                        Text(hub.status(provider)).font(.callout).foregroundStyle(.second)
                            .fixedSize(horizontal: false, vertical: true)
                        if let gap = provider.info.gap {
                            Text(gap).font(.caption).foregroundStyle(.second).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Button((connected ? "Disconnect " : "Connect ") + provider.displayName) {
                        hub.configure(provider)
                    }.disabled(hub.busy || model.paths == nil)
                }
                if connected && provider.reportsUsage {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("Show \(provider.displayName) usage limits", isOn: Binding(
                            get: { hub.usage.enabled.contains(provider) },
                            set: { hub.setUsage(provider, enabled: $0) }))
                            .disabled(hub.busy || model.paths == nil)
                        Text(hub.usageNote(provider))
                            .font(.caption).foregroundStyle(.second).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, 34)
                }
                if connected && provider.takesAnswers { answering(hub) }
            }
        }
    }

    private func answering(_ hub: AgentHub) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Answer Claude from the notch", isOn: Binding(
                get: { hub.answering.contains(.claude) }, set: { hub.setAnswering(.claude, enabled: $0) }))
                .disabled(hub.busy || model.paths == nil)
            Text("Shows each full request with Allow and Deny. You can still answer in Claude. Arrive never decides by itself. Start a new Claude session after changing this.")
                .font(.caption).foregroundStyle(.second).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 34)
    }
}
