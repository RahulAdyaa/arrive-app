import AppKit
import ArriveIPC
import Combine
import SwiftUI

/// Which agents are on this Mac. Only asks whether an app, a program or a
/// settings folder exists. Nothing is opened or read. The only folders it
/// lists are the ones that hold a program folder for each version of Node.
enum AgentFinder {
    static let shared = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/run/current-system/sw/bin"]

    /// Where installers and version managers put programs. An app opened from
    /// the Finder doesn't get the PATH that a terminal has.
    static func own(_ home: URL) -> [String] {
        let fixed = [".local/bin", ".npm-global/bin", ".npm-packages/bin", ".bun/bin", ".opencode/bin", ".claude/local",
                     ".volta/bin", ".cargo/bin", ".deno/bin", ".yarn/bin", "bin", "Library/pnpm", "Library/pnpm/bin",
                     ".local/share/mise/shims", ".asdf/shims", ".nodenv/shims", ".nix-profile/bin"]
        let versions = [(".nvm/versions/node", "bin"), (".local/share/fnm/node-versions", "installation/bin"),
                        ("Library/Application Support/fnm/node-versions", "installation/bin")]
        return fixed.map { home.appendingPathComponent($0).path } + versions.flatMap { folder, rest in
            let place = home.appendingPathComponent(folder)
            return ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? []).sorted().reversed().prefix(20)
                .map { place.appendingPathComponent($0).appendingPathComponent(rest).path }
        }
    }

    static func found(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                      programs: [String] = shared,
                      hasApp: (String) -> Bool = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil })
        -> [AgentProvider] {
        let fm = FileManager.default
        let folders = programs + own(home)
        return AgentProvider.allCases.filter { provider in
            let info = provider.info
            return info.apps.contains { hasApp($0.id) } ||
                info.folder.map { fm.fileExists(atPath: home.appendingPathComponent($0).path) } == true ||
                folders.contains { folder in info.commands.contains { fm.isExecutableFile(atPath: folder + "/" + $0) } }
        }
    }
}

/// What is ticked. Whether something is on or working is the model's to say.
@MainActor
final class SetupChoices: ObservableObject {
    let found: [AgentProvider]
    @Published var agents: Set<AgentProvider>
    @Published var music: Bool
    @Published var downloads: Bool

    /// Music and downloads start ticked only the first time. Later they may
    /// be off because somebody turned them off.
    init(found: [AgentProvider] = AgentFinder.found(), first: Bool) {
        self.found = found
        agents = Set(found)
        music = first
        downloads = first
    }

    func newAgents(_ model: HubModel) -> [AgentProvider] {
        found.filter { agents.contains($0) && !model.agents.enabled.contains($0) }
    }

    /// Found, but not wanted.
    func skipped(_ model: HubModel) -> [AgentProvider] {
        found.filter { !agents.contains($0) && !model.agents.enabled.contains($0) }
    }

    func hasWork(_ model: HubModel) -> Bool {
        !newAgents(model).isEmpty || music && !model.showsPlayback || downloads && !model.showBrowserDownloads
    }

    func turnOn(_ model: HubModel) {
        guard model.paths != nil, !model.agents.busy else { return }
        model.agents.decline(skipped(model))
        model.agents.connect(newAgents(model))
        if downloads && !model.showBrowserDownloads { model.toggleBrowserDownloads() }
        if music { model.turnOnPlayback() } else { model.declinePlayback() }
    }
}

struct SetupView: View {
    @ObservedObject var model: HubModel
    @ObservedObject var choices: SetupChoices
    let close: () -> Void

    private var hub: AgentHub { model.agents }
    @Environment(\.colorScheme) private var scheme
    /// The buttons depend on which apps are open.
    @State private var appChanges = 0
    private static let appChange = Publishers.Merge(
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification),
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))
        .receive(on: RunLoop.main)
    /// A look at a file's date. Codex itself is asked only after a change.
    private let pulse = Timer.publish(every: 2, tolerance: 0.5, on: .main, in: .common).autoconnect()
    private var amber: Color { scheme == .dark ? .orange : Color(red: 0.62, green: 0.31, blue: 0) }
    private var green: Color { scheme == .dark ? .green : Color(red: 0.08, green: 0.48, blue: 0.2) }

    var body: some View {
        let _ = appChanges
        let work = choices.hasWork(model) || hub.busy
        let left = work ? [] : choices.found.filter { hub.setup($0) == .stepLeft }
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(work ? "Set up Arrive" : left.isEmpty ? "Arrive is ready" : left.count == 1 ? "One step left" : "\(left.count) steps left")
                    .font(.system(size: 22, weight: .bold))
                Text(subtitle(work: work, left: left.count)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            section("Your agents") {
                if choices.found.isEmpty {
                    Text("No agents found on this Mac.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                ForEach(Array(choices.found.enumerated()), id: \.element) { index, provider in
                    if index > 0 { Divider().padding(.leading, 38) }
                    agent(provider)
                    if provider == left.first { guide(provider, hub.step(provider)) }
                }
            }
            if left.isEmpty { section("Also show") {
                extra("Music", "music.note", .indigo, on: model.showsPlayback, tick: $choices.music,
                      before: Self.musicQuestions, after: "macOS asks when something plays.")
                    .help(PlaybackSetup.disclosure)
                Divider().padding(.leading, 38)
                extra("Downloads", "arrow.down", .blue, on: model.showBrowserDownloads, tick: $choices.downloads,
                      before: "From any browser.", after: model.downloadFoldersLine)
            } }
            if let issue = model.problem ?? hub.issue {
                Text(issue).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if work {
                Text("Your agents’ settings are backed up first. You can turn everything off again in the ⋯ menu.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if left.isEmpty {
                Button { if work { choices.turnOn(model) } else { close() } } label: {
                    Text(work ? "Turn On" : "Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                .disabled(hub.busy || work && model.paths == nil)
            } else {
                Button(action: close) { Text("Later").frame(maxWidth: .infinity) }
                    .controlSize(.large).help("The open notch keeps a small reminder.")
            }
        }
        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 24)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(.indigo)
        .onExitCommand(perform: close)
        .onReceive(Self.appChange) { _ in appChanges += 1 }
        .onReceive(pulse) { _ in hub.checkCodex() }
        .onAppear { hub.checkCodex() }
        .background { Button("Close", action: close).keyboardShortcut("w").hidden() }
    }

    private func subtitle(work: Bool, left: Int) -> String {
        if work { return NotchPlacement.isOnThisMac ? "Choose what your notch shows." : "Choose what Arrive shows. It lives in the menu bar until this Mac shows a notch." }
        return left == 0 ? "Start a task in any of your agents and it appears by itself."
            : "Only you can do this. Arrive notices when it’s done."
    }

    /// What to click, in order, right below its agent.
    private func guide(_ provider: AgentProvider, _ step: AgentStep) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .openLink = step.action { stepButton(provider, step) }
            ForEach(Array(step.how.enumerated()), id: \.offset) { index, text in
                // The last one only explains what Codex shows.
                let note = provider == .codex && index == step.how.count - 1
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(note ? "" : "\(index + 1).").monospacedDigit().foregroundStyle(.secondary).frame(width: 14, alignment: .trailing)
                    Text(text).foregroundStyle(note ? .secondary : .primary).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12.5))
                .accessibilityElement(children: .combine)
            }
            if step.action == .reopen { stepButton(provider, step) }
        }
        .padding(.leading, 38).padding(.bottom, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stepButton(_ provider: AgentProvider, _ step: AgentStep) -> some View {
        Button(step.title) { hub.take(step, for: provider) }
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            .help(step.action == .reopen ? "Asks \(provider.displayName) to quit, then opens it again." : "")
            .padding(.vertical, 3)
    }

    static var musicQuestions: String {
        if #available(macOS 14.2, *) { "Reads titles and loudness in every app, saves nothing. macOS will ask." }
        else { "macOS will ask for each player." }
    }

    private func section(_ title: String, @ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 0, content: rows)
                .padding(.horizontal, 12).padding(.vertical, 2)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func agent(_ provider: AgentProvider) -> some View {
        let state = hub.setup(provider)
        let step = state == .waiting ? hub.step(provider) : nil
        return row(provider.displayName, line: line(provider, state), failed: state == .off, badge: AgentBadge(provider: provider)) {
            switch state {
            case .connecting: ProgressView().controlSize(.small)
            case .working: self.state(hub.hasReported(provider) ? "Working" : "Connected")
            case .stepLeft: Text("One step left").font(.system(size: 12, weight: .semibold)).foregroundStyle(amber)
            case .waiting: if let step, step.action != nil { Button(step.title) { hub.take(step, for: provider) } }
            case .off:
                if !hub.enabled.contains(provider) {
                    tick(provider.displayName, Binding(get: { choices.agents.contains(provider) },
                        set: { if $0 { choices.agents.insert(provider) } else { choices.agents.remove(provider) } }))
                }
            }
        }
    }

    private func line(_ provider: AgentProvider, _ state: AgentSetup) -> String? {
        switch state {
        case .off: hub.failures[provider]
        case .connecting: hub.reopening.contains(provider) ? "Reopening…" : "Connecting…"
        // An open session read its settings before Arrive was there.
        case .waiting: provider.info.restarts || provider == .codex ? "Waiting for its first task." : "Waiting for its first task in a new session."
        case .stepLeft, .working: nil
        }
    }

    private func extra(_ name: String, _ symbol: String, _ color: Color, on: Bool, tick: Binding<Bool>,
                       before: String, after: String) -> some View {
        row(name, line: on ? after : before, badge: Image(systemName: symbol).font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white).frame(width: 24, height: 24)
            .background(color, in: RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)) {
            if on { state("On") } else { self.tick(name, tick) }
        }
    }

    private func row(_ name: String, line: String?, failed: Bool = false, badge: some View,
                     @ViewBuilder _ end: () -> some View) -> some View {
        HStack(spacing: 14) {
            badge
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13, weight: .semibold))
                if let line {
                    Text(line).font(.system(size: 12)).foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            end()
        }
        .padding(.vertical, 7)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func tick(_ name: String, _ on: Binding<Bool>) -> some View {
        Toggle(name, isOn: on).toggleStyle(.checkbox).labelsHidden().disabled(hub.busy)
    }

    private func state(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(green)
    }
}

/// An ordinary window, so it stays while somebody approves or reopens an agent.
@MainActor
final class SetupPresenter: NSObject, NSWindowDelegate {
    private let model: HubModel
    private(set) var window: NSWindow?

    init(model: HubModel) { self.model = model }

    func show(first: Bool, choices: SetupChoices? = nil) {
        if window == nil {
            let host = NSHostingController(rootView: SetupView(model: model, choices: choices ?? SetupChoices(first: first),
                                                               close: { [weak self] in self?.window?.close() }))
            host.sizingOptions = [.preferredContentSize]
            let next = NSWindow(contentViewController: host)
            next.styleMask = [.titled, .closable, .fullSizeContentView]
            next.title = "Set up Arrive"
            next.titleVisibility = .hidden
            next.titlebarAppearsTransparent = true
            next.isMovableByWindowBackground = true
            next.isReleasedWhenClosed = false
            next.delegate = self
            next.setContentSize(host.view.fittingSize)
            next.center()
            window = next
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}
