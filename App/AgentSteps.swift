import AppKit
import ArriveIPC

/// The agents' own apps, as far as setup needs them. Tests use made-up ones.
@MainActor
struct AgentApps {
    struct Running {
        let place: URL
        let launched: Date?
        /// Asks like ⌘Q does. The app may refuse, or ask to save first.
        let quit: () -> Void
        let hasQuit: () -> Bool
    }
    var running: (AgentProvider) -> [Running]
    var place: (AgentProvider) -> URL?
    var open: (URL) async -> Void
    /// How long an app gets to quit.
    var patience: Duration = .seconds(6)

    static let real = AgentApps(
        running: { provider in
            provider.info.apps.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0.id) }.compactMap { app in
                app.bundleURL.map { place in
                    Running(place: place, launched: app.launchDate, quit: { app.terminate() }, hasQuit: { app.isTerminated })
                }
            }
        },
        place: { $0.info.apps.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) }.first },
        open: { place in
            _ = try? await NSWorkspace.shared.openApplication(at: place, configuration: NSWorkspace.OpenConfiguration())
        })
}

/// What is left for the person after connecting an agent, until its first
/// event arrives, and the button that does it.
struct AgentStep: Equatable {
    enum Action: Equatable { case reopen, open }
    let line: String
    var action: Action?
    var title = ""
}

extension AgentHub {
    func step(_ provider: AgentProvider) -> AgentStep {
        let name = provider.displayName
        // Codex runs no hook before the person has approved it there.
        if provider == .codex, apps.place(provider) != nil {
            return AgentStep(line: provider.info.nextStep, action: .open, title: "Open Codex")
        }
        guard provider.info.restarts else { return AgentStep(line: provider.info.nextStep) }
        if reopening.contains(provider) { return AgentStep(line: "Reopening \(name)…") }
        let running = apps.running(provider)
        if running.contains(where: { isOld($0, provider) }) {
            if stayedOpen.contains(provider) || hasTask(provider) { return AgentStep(line: "Finish there, then reopen it.") }
            return AgentStep(line: "Finish tasks there first.", action: .reopen, title: "Reopen")
        }
        if !running.isEmpty { return AgentStep(line: "Start a task there.") }
        // Only its command is here, or the app is closed.
        guard apps.place(provider) != nil else { return AgentStep(line: "Start a new \(name) session.") }
        return AgentStep(line: "Open it and start a task.", action: .open, title: "Open")
    }

    /// Started before it was connected, so it doesn't know about Arrive.
    private func isOld(_ app: AgentApps.Running, _ provider: AgentProvider) -> Bool {
        guard let since = connectedAt[provider], let launched = app.launched else { return true }
        return launched <= since
    }

    func take(_ step: AgentStep, for provider: AgentProvider) {
        switch step.action {
        case .open:
            guard let place = apps.place(provider) else { return }
            Task { await apps.open(place) }
        case .reopen: reopen(provider)
        case nil: break
        }
    }

    /// Never by force. An app that stays open keeps everything as it was.
    private func reopen(_ provider: AgentProvider) {
        // Things may have changed since the button was drawn.
        guard enabled.contains(provider), !hasReported(provider), !reopening.contains(provider), !hasTask(provider) else {
            onChange?()
            return
        }
        let old = apps.running(provider).filter { isOld($0, provider) }
        guard !old.isEmpty else { onChange?(); return }
        if connectedAt[provider] == nil { connectedAt[provider] = .now }
        stayedOpen.remove(provider)
        reopening.insert(provider)
        onChange?()
        Task {
            old.forEach { $0.quit() }
            let end = ContinuousClock.now + apps.patience
            while ContinuousClock.now < end, !old.allSatisfy({ $0.hasQuit() }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            for app in old {
                if app.hasQuit() { await apps.open(app.place) } else { stayedOpen.insert(provider) }
            }
            reopening.remove(provider)
            onChange?()
        }
    }
}
