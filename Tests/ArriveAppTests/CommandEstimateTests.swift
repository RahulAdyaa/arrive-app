import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// Exercise the packaged reporter and actual SwiftUI hover view without
/// interacting with the user's commands, installed session or notifications.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_ETA_CLI"] != nil))
@MainActor func fourRealSleepRunsLearnOnFourth() async throws {
    _ = NSApplication.shared
    let cli = try #require(ProcessInfo.processInfo.environment["ARRIVE_TEST_ETA_CLI"])
    try #require(cli.hasPrefix("/"))
    let suite = "arrive-q3-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
    let project = paths.directory.appendingPathComponent("Personal project")
    let model = HubModel(defaults: defaults)
    let server = HubServer(paths: paths) { job in
        try DispatchQueue.main.sync { try model.accept(job) }
    }
    defer {
        model.stop()
        server.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: paths.directory)
    }
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    try server.start()
    model.paths = paths
    let digest = RunContext.digest(command: "sleep", directory: project.path)
    let renderer = PeekCardRenderTests()
    // The fifth command uses a different argument to exercise a live overrun.
    for n in 1...5 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["run", "sleep", n == 5 ? "7" : "5"]
        process.environment = ["ARRIVE_HOME": paths.directory.path, "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = project
        process.standardInput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while model.active.isEmpty && process.isRunning && .now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.active.count == 1)
        try await Task.sleep(for: .milliseconds(n == 5 ? 5_600 : 1_050))
        let snapshot = NotchPeek(model: model)
        let row = try #require(snapshot.rows.first)
        let now = Date()
        try #require(row.title == "sleep" && row.status == .running)
        #expect(row.eta == nil && row.progress == nil && Summary(model).fraction == nil)
        print("Q3 run \(n) · sleep \(n == 5 ? 7 : 5) · \(row.spokenLabel(at: now))")
        if n <= 3 {
            #expect(row.estimate(at: now) == nil)
        } else {
            let estimate = try #require(row.estimate(at: now))
            #expect(estimate.usual == "Usually 5 sec")
            if n == 4 {
                #expect(estimate.message.hasPrefix("About ") && estimate.message.hasSuffix(" sec left"))
            } else {
                #expect(estimate.message == "Taking longer than usual")
            }
        }
        try renderer.render(snapshot, summary: Summary(model), dark: true, name: "run-\(n)",
                            date: now, outputKey: "ARRIVE_TEST_Q3")
        while process.isRunning && .now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(!process.isRunning && process.terminationStatus == 0)
        let end = try #require(model.store.records[row.id])
        #expect(end.activity.state == .succeeded)
        #expect(JobPresentation(end, model: model).usualDuration == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: paths.directory.path)
            .allSatisfy { !$0.hasPrefix("runcontext-") })
        if n == 3 {
            // Reopen from disk before the first prediction.
            model.paths = paths
            let saved = try #require(DurationHistory(paths: paths).usualDuration(for: digest))
            #expect(abs(saved - 5) < 0.5)
            let url = paths.directory.appendingPathComponent("durations-v2.json")
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            let disk = try String(contentsOf: url, encoding: .utf8)
            #expect(!disk.contains("sleep") && !disk.contains(project.path))
        }
    }
    model.clearTimeEstimates()
    #expect(DurationHistory(paths: paths).isEmpty)
    #expect(model.visible.count == 5)
}
