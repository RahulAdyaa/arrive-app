import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// One click on an agent opens its conversation, wherever it is shown.
/// A private panel, made-up agents and local events. Nothing leaves the test.
@MainActor
struct AgentClickTests {
    @MainActor private final class Stage {
        let model: HubModel, presenter: NotchPanelPresenter, panel: NSPanel, host: NotchHostingView
        let defaults: UserDefaults, suite: String, screen: NSScreen
        var opened: [String] = [], details = 0
        var content: NotchButton.Content { host.rootView.content }

        init?(agents: Int) throws {
            _ = NSApplication.shared
            guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return nil }
            self.screen = screen
            suite = "AgentClick-" + UUID().uuidString
            defaults = try #require(UserDefaults(suiteName: suite))
            defaults.set(["claude", "antigravity"], forKey: "agentProviders")
            model = HubModel(defaults: defaults, clock: { 0 })
            let start = Date()
            let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
            presenter = NotchPanelPresenter(model: model, reduceMotion: { false }, trackMouse: false, look: { nil })
            model.agents.isFrontmost = { _ in false }
            for n in 0..<agents {
                model.agents.receive(.init(provider: .claude, session: "S\(n)", event: "UserPromptSubmit",
                    at: start - Double(n + 1), application: "com.anthropic.claudefordesktop", project: "made-up-\(n)", applicationPID: 42))
            }
            presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
            panel = try #require(NSApp.windows.first {
                !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
            } as? NSPanel)
            host = try #require(panel.contentView as? NotchHostingView)
            model.agents.jump = { [unowned self] in opened.append($0.id); return true }
            presenter.onClick = { [unowned self] _, _ in details += 1 }
        }

        func close() {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }

        var camera: CGRect { content.placement!.frame }
        /// The middle of a row, where the pointer would rest on its name.
        func row(_ n: Int) -> CGPoint { CGPoint(x: camera.midX - 60, y: camera.minY - NotchPeek.top - 20 - CGFloat(n) * 43) }

        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1))
            if type == .mouseMoved { host.mouseMoved(with: event) } else { panel.sendEvent(event) }
        }
        func click(_ point: CGPoint) async throws {
            try send(.leftMouseDown, point)
            try await Task.sleep(for: .milliseconds(60))
            try send(.leftMouseUp, point)
            await Task.yield()
        }
        func receive(_ session: String, _ event: String) {
            model.agents.receive(.init(provider: .claude, session: session, event: event,
                application: "com.anthropic.claudefordesktop", project: "made-up", applicationPID: 42))
        }
        func ask(_ session: String) async throws {
            receive(session, "UserPromptSubmit")
            receive(session, "PermissionRequest")
            try await until { model.agents.waiting.first?.id == "claude:" + session }
            presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
            if !content.isOpen, let event = NotchEvent(waiting: model.agents.waiting) { presenter.enqueue(event) }
        }
        /// As if S1 had just asked, or finished, and the card is fully out.
        func showCard(_ event: String) async throws {
            model.agents.receive(.init(provider: .claude, session: "S1", event: event,
                application: "com.anthropic.claudefordesktop", project: "made-up-1", applicationPID: 42))
            func next() -> NotchEvent? {
                event == "Stop" ? model.agents.rows.first { $0.state == .finished }.map(NotchEvent.init(finished:))
                    : NotchEvent(waiting: model.agents.waiting)
            }
            try await until { next() != nil }
            presenter.enqueue(try #require(next()))
            try await until { host.event != nil }
            try await Task.sleep(for: .milliseconds(500))
        }
        func settle() async throws { try await until { content.settled } }
        func until(_ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !done() && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(done())
        }
        func hover() async throws {
            try send(.mouseMoved, CGPoint(x: camera.midX, y: camera.midY))
            try await until { content.isOpen }
        }
    }

    /// The rows can be read long before the opening has settled.
    @Test(arguments: [260, 600])
    func oneClickInTheHoverListOpensThatAgent(after ms: Int) async throws {
        guard let stage = try Stage(agents: 2) else { return }
        defer { stage.close() }
        try await stage.hover()
        try await Task.sleep(for: .milliseconds(ms))
        try await stage.click(stage.row(1))
        #expect(stage.opened == ["claude:S1"] && stage.details == 0)
        #expect(!stage.content.isOpen)
    }

    /// The card used to turn into the list below a pointer that was about to click.
    @Test(arguments: ["PermissionRequest", "Stop"], [150, 600])
    func oneClickOnACardOpensItsAgent(event: String, after ms: Int) async throws {
        guard let stage = try Stage(agents: 2) else { return }
        defer { stage.close() }
        try await stage.showCard(event)
        let point = CGPoint(x: stage.camera.midX - 60, y: stage.camera.minY - 14)
        try stage.send(.mouseMoved, point)
        try await Task.sleep(for: .milliseconds(ms))
        #expect(stage.host.event?.agentID == "claude:S1" && !stage.content.isOpen)
        try await stage.click(point)
        #expect(stage.opened == ["claude:S1"] && stage.details == 0)
    }

    /// Antigravity can only be brought forward. The notch then says which chat
    /// it was, after a click in the list and after one on a card.
    @Test(arguments: [false, true])
    func aChatWithoutALinkIsNamedAfterTheClick(card: Bool) async throws {
        guard let stage = try Stage(agents: 0) else { return }
        defer { stage.close() }
        stage.model.onEvent = { [presenter = stage.presenter] in presenter.enqueue($0) }
        for event in card ? ["UserPromptSubmit", "Stop"] : ["UserPromptSubmit"] {
            stage.model.agents.receive(.init(provider: .antigravity, session: "A", event: event, application: "com.google.antigravity",
                                             project: "made-up", title: "Fix the login", applicationPID: 42))
        }
        stage.presenter.refresh(summary: Summary(stage.model), visible: true, screens: [stage.screen])
        if card {
            let row = try #require(stage.model.agents.rows.first)
            stage.presenter.enqueue(NotchEvent(finished: row))
            try await stage.until { stage.host.event?.kind == .agentFinished }
            try await Task.sleep(for: .milliseconds(500))
            try await stage.click(CGPoint(x: stage.camera.midX - 60, y: stage.camera.minY - 14))
        } else {
            try await stage.hover()
            try await Task.sleep(for: .milliseconds(600))
            try await stage.click(stage.row(0))
        }
        #expect(stage.opened == ["antigravity:A"] && stage.details == 0)
        try stage.send(.mouseMoved, CGPoint(x: stage.camera.midX, y: stage.camera.minY - 400))
        try await stage.until { stage.host.event?.kind == .find }
        #expect(stage.host.event?.subtitle == "Choose this chat in Antigravity")
    }

    /// A new request moves every row down. A click aimed at the old place
    /// must not open the agent that has just slid there.
    @Test(arguments: [200, 900])
    func aRowThatJustMovedUnderThePointerCannotBeOpened(after ms: Int) async throws {
        guard let stage = try Stage(agents: 2) else { return }
        defer { stage.close() }
        try await stage.hover()
        try await Task.sleep(for: .milliseconds(ms))
        try await stage.ask("NEW")
        #expect(stage.content.peek?.agents.map(\.id) == ["claude:NEW", "claude:S0", "claude:S1"])
        try await stage.click(stage.row(0))
        try await stage.click(stage.row(1))
        #expect(stage.opened.isEmpty && stage.details == 0)
        try await Task.sleep(for: .milliseconds(500))
        try await stage.click(stage.row(1))
        #expect(stage.opened == ["claude:S0"])
    }

    @Test func aCardThatJustChangedItsAgentCannotBeOpened() async throws {
        guard let stage = try Stage(agents: 2) else { return }
        defer { stage.close() }
        try await stage.showCard("PermissionRequest")
        let point = CGPoint(x: stage.camera.midX - 60, y: stage.camera.minY - 14)
        try stage.send(.mouseMoved, point)
        // S1 goes on working and another agent asks.
        stage.receive("S1", "Stop")
        try await stage.ask("NEW")
        #expect(stage.host.event?.agentID == "claude:NEW")
        try await stage.click(point)
        #expect(stage.opened.isEmpty)
        try await Task.sleep(for: .milliseconds(500))
        try await stage.click(point)
        #expect(stage.opened == ["claude:NEW"] && stage.details == 0)
    }

    /// Resting on the camera still opens the list, also while a card shows.
    @Test func theCameraStillOpensTheListAndTheRestOfTheNotchThePanel() async throws {
        guard let stage = try Stage(agents: 2) else { return }
        defer { stage.close() }
        try await stage.showCard("Stop")
        try await stage.hover()
        #expect(stage.host.event == nil && stage.opened.isEmpty)
        try await stage.settle()
        // Beside the camera, above the rows.
        try await stage.click(CGPoint(x: stage.camera.midX, y: stage.camera.midY))
        #expect(stage.opened.isEmpty && stage.details == 1)
    }

    @Test func oneClickInTheBigPanelOpensTheAgentFromTheFirstMoment() async throws {
        guard let stage = try Stage(agents: 1) else { return }
        defer { stage.close() }
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let details = DetailsPresenter(model: stage.model)
        defer { details.close(animated: false) }
        for (ms, active) in [(0, true), (100, true), (500, true), (500, false)] {
            stage.opened = []
            details.show(anchor: stage.camera, screen: stage.screen)
            try await Task.sleep(for: .milliseconds(ms))
            let panel = try #require(NSApp.windows.first { !prior.contains(ObjectIdentifier($0)) && $0.title == "Arrive" })
            if !active { panel.resignKey() }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 120, y: panel.frame.height - 56),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            await Task.yield()
            #expect(stage.opened == ["claude:S0"])
            details.close(animated: false)
        }
    }
}
