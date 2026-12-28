import Foundation
import HubCore
import Testing
@testable import Arrive

@MainActor
struct GroupAlertTests {
    private let defaults = UserDefaults(suiteName: "GroupAlerts-" + UUID().uuidString)!
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func job(_ state: ActivityState = .running, source: String = "cli",
                     replacing prior: Activity? = nil) -> Activity {
        Activity(source: prior?.source ?? source, id: prior?.id ?? UUID().uuidString.lowercased(),
                 seq: (prior?.seq ?? 0) + 1, title: "make", state: state,
                 startedAt: start, updatedAt: start.addingTimeInterval(prior == nil ? 0 : 12))
    }

    @Test(arguments: [ActivityState.succeeded, .cancelled, .failed])
    func mutedGroupPreservesProgressAndIndividualFailures(outcome: ActivityState) throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var alerts = [HubAlert](), events = [NotchEvent]()
        model.onAlert = { alerts.append($0) }
        model.onEvent = { events.append($0) }
        let first = job(), second = job(source: "cli.zsh")
        try model.accept(first)
        try model.accept(second)
        model.waitForSelection()
        #expect(model.groupAlertsOn)
        model.toggleGroupAlerts()
        try model.accept(job(.succeeded, replacing: first))
        let end = job(outcome, replacing: second)
        try model.accept(end)
        try model.accept(end)
        #expect(model.store.group?.isSettled == true)
        #expect(model.store.group?.isReady == (outcome == .succeeded))
        #expect(alerts == (outcome == .failed ? [.failed(end)] : []))
        #expect(events.map(\.kind) == (outcome == .failed ? [.group, .failed] : [.group]))
        model.toggleGroupAlerts()
        #expect(!model.groupAlertsOn)
        #expect(!model.notificationsOn && defaults.object(forKey: "notificationsOn") == nil)
    }

    @Test func waitRespectsTheSelectionDisplayedDuringOpening() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        let first = job(), second = job(), third = job()
        for frame in [first, second, third] { try model.accept(frame) }
        let shown = NotchPeek(model: model)
        #expect(shown.waitTitle == "Wait for All 3")
        try model.accept(job())
        model.waitForJobs(shown.selection)
        #expect(model.store.group?.members == [first.key, second.key, third.key])
        model.dismissGroup()
        try model.accept(job(.succeeded, replacing: first))
        model.waitForJobs(shown.selection)
        #expect(model.store.group == nil)
    }

    @Test func mutingIsLocalToTheCurrentGroup() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var alerts = [HubAlert]()
        model.onAlert = { alerts.append($0) }
        let first = job(), second = job()
        try model.accept(first)
        try model.accept(second)
        model.waitForSelection()
        model.toggleGroupAlerts()
        let outside = job(.succeeded)
        try model.accept(outside)
        try model.accept(job(.succeeded, source: "cli.zsh"))
        let failure = job(.failed, replacing: first)
        try model.accept(failure)
        try model.accept(job(.succeeded, replacing: second))
        #expect(alerts == [.succeeded(outside), .failed(failure)])

        model.dismissGroup()
        let third = job(), fourth = job(source: "cli.zsh")
        try model.accept(third)
        try model.accept(fourth)
        model.waitForSelection()
        #expect(model.groupAlertsOn)
        try model.accept(job(.succeeded, replacing: third))
        try model.accept(job(.succeeded, replacing: fourth))
        #expect(alerts == [.succeeded(outside), .failed(failure), .allReady(2)])
    }

    @Test func togglePublishesAndReenablingRestoresTheFinishAlert() async throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var alerts = [HubAlert](), published = [Bool]()
        model.onAlert = { alerts.append($0) }
        model.onChange = { [weak model] in
            if let model { published.append(model.groupAlertsOn) }
        }
        model.toggleGroupAlerts()
        #expect(model.groupAlertsOn)
        let first = job(), second = job()
        try model.accept(first)
        try model.accept(second)
        model.waitForSelection()
        for (step, enabled) in [true, false, true].enumerated() {
            if step > 0 { model.toggleGroupAlerts() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while published.last != enabled && .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(published.last == enabled)
        }
        try model.accept(job(.succeeded, replacing: first))
        try model.accept(job(.succeeded, replacing: second))
        #expect(alerts == [.allReady(2)])
    }
}
