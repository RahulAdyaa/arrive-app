import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive
@testable import ArriveActions

// Replay the same recording under different repository names. When a test
// supplies paths, send through the paired socket off the UI actor as well.
private func replayRun(repository: String, at date: Date, paths: HubPaths? = nil,
                       failed: Bool = false) async throws -> [Activity] {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ActionsProducerTests/Fixtures")
    let target = try #require(RunTarget(repository, "30433642"))
    let http = try #require(HTTPURLResponse(url: target.endpoint, statusCode: 200,
                                           httpVersion: "HTTP/1.1", headerFields: nil))
    var json = ["in_progress.json", failed ? "failure.json" : "success.json"].makeIterator()
    var frames = [Activity]()
    var now = date
    let client = paths.map { HubClient(paths: $0, source: Follower.source) }
    defer { client?.close() }
    let producer = Follower(target: target, get: { _ in
        let next = json.next()
        let path = folder.appendingPathComponent(try #require(next))
        return Page(http: http, body: try Data(contentsOf: path))
    }, publish: { job in
        if let client {
            let applied = try client.send(job)
            try #require(applied)
        }
        frames.append(job)
    }, now: { now }, sleep: { now.addTimeInterval($0) })
    let state = try await producer.follow()
    #expect(state == (failed ? ActivityState.failed : .succeeded))
    try #require(frames.count == 2)
    return frames
}

@MainActor
struct ActionsGroupTests {
    @Test func workflowsAreDistinctInArriveAndPrivateInNotificationCenter() async throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2020-01-22T19:33:18Z"))
        let first = try await replayRun(repository: "org/arrive", at: date)
        let second = try await replayRun(repository: "org/website", at: date, failed: true)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var alerts = [HubAlert]()
        model.onAlert = { alerts.append($0) }
        try model.accept(first[0])
        try model.accept(second[0])
        let peek = NotchPeek(model: model)
        #expect(Set(peek.rows.map(\.title)) == ["arrive · Build", "website · Build"])
        #expect(peek.rows.allSatisfy { $0.runNumber == nil && $0.id.sourceLabel == "GitHub" })
        if ProcessInfo.processInfo.environment["ARRIVE_TEST_Q5"] != nil {
            _ = NSApplication.shared
            try PeekCardRenderTests().render(peek, summary: Summary(model), dark: true, name: "two-workflows",
                                             date: date, outputKey: "ARRIVE_TEST_Q5")
        }

        model.waitForSelection()
        try model.accept(first[1])
        #expect(alerts.isEmpty)
        try model.accept(second[1])
        try #require(alerts.count == 1)
        let group = model.notificationContent(for: alerts[0])
        #expect(group.title == "GitHub Actions failed")
        #expect(group.body == "1 of 2 ready, 1 failed")
        #expect(model.notificationContent(for: .succeeded(first[1])).body == "GitHub Actions")
        #expect(model.notificationContent(for: .failed(second[1])).body == "GitHub Actions")
        #expect(NotchEvent(.failed(second[1]), model: model).title == "website · Build")
    }

    @Test func pairedWorkflowAndExportAlertOnlyWhenBothFinish() async throws {
        let suite = "arrive-actions-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        try paths.pair(Follower.source)
        let model = HubModel(defaults: defaults)
        let date = try #require(ISO8601DateFormatter().date(from: "2020-01-22T19:33:18Z"))
        let export = Activity(source: "example.python", id: UUID().uuidString.lowercased(), seq: 1,
                              title: "Python export", state: .running, progress: 0.5,
                              startedAt: date.addingTimeInterval(-4), updatedAt: date)
        try model.accept(export)
        var alerts: [HubAlert] = []
        model.onAlert = { alerts.append($0) }
        var running: (NotchPeek, Summary)?
        let server = HubServer(paths: paths) { job in
            try DispatchQueue.main.sync {
                let applied = try model.accept(job)
                if job.state == .running {
                    model.waitForSelection()
                    running = (NotchPeek(model: model), Summary(model))
                }
                return applied
            }
        }
        try server.start()
        defer { server.stop(); model.stop() }
        let frames = try await replayRun(repository: "org/project", at: date, paths: paths)
        #expect(frames.allSatisfy { $0.title == "project · Build" })
        let initial = try #require(running)
        #expect(initial.0.rows.contains { $0.title == "project · Build" })
        #expect(initial.0.group?.total == 2)
        #expect(model.store.group?.readyCount == 1)
        #expect(alerts.isEmpty)
        let partial = (NotchPeek(model: model), Summary(model))
        try model.accept(Activity(source: export.source, id: export.id, seq: 2, title: export.title,
                                  state: .succeeded, progress: 1, startedAt: export.startedAt,
                                  updatedAt: date.addingTimeInterval(6)))
        #expect(alerts == [.allReady(2)])
        guard ProcessInfo.processInfo.environment["ARRIVE_TEST_Q5"] != nil else { return }
        _ = NSApplication.shared
        let render = PeekCardRenderTests()
        try render.render(initial.0, summary: initial.1, dark: true, name: "watching",
                          date: date, outputKey: "ARRIVE_TEST_Q5")
        try render.render(partial.0, summary: partial.1, dark: true, name: "workflow-finished",
                          date: date.addingTimeInterval(5), outputKey: "ARRIVE_TEST_Q5")
        try render.render(NotchPeek(model: model), summary: Summary(model), dark: true, name: "both-ready",
                          date: date.addingTimeInterval(6), outputKey: "ARRIVE_TEST_Q5")
    }
}
