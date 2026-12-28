import ArriveIPC
import Foundation
import HubCore
import Testing
@testable import Arrive

@MainActor
struct TerminalNotificationTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "ArriveHook-" + UUID().uuidString)!)

    @discardableResult
    private func record(_ source: String, _ state: ActivityState, replacing prior: Activity? = nil) throws -> Activity {
        let now = Date()
        let job = Activity(source: source, id: prior?.id ?? UUID().uuidString.lowercased(),
                           seq: (prior?.seq ?? 0) + 1, title: "make", state: state,
                           startedAt: prior?.startedAt ?? now, updatedAt: now)
        try model.accept(job)
        return job
    }

    @Test func onlyStandaloneHookSuccessIsQuiet() throws {
        defer { model.stop() }
        var alerts: [HubAlert] = []
        model.onAlert = { alerts.append($0) }
        let running = try record("cli.zsh", .running)
        let done = try record("cli.zsh", .succeeded, replacing: running)
        try model.accept(done)
        try record("cli.zsh", .succeeded) // first report can be terminal after reconnect
        #expect(alerts.isEmpty)
        #expect(model.visible.count == 2 && model.active.isEmpty)
        #expect(Summary(model).status == .succeeded)
        let failure = try record("cli.zsh", .failed)
        try model.accept(failure)
        try record("cli.zsh", .cancelled)
        let explicit = try record("cli", .succeeded)
        let other = try record("files", .succeeded)
        #expect(alerts == [.failed(failure), .succeeded(explicit), .succeeded(other)])
        #expect(model.notificationContent(for: alerts[0]).title == "Job failed")
        #expect(model.notificationContent(for: alerts[1]).title == "Job finished")
    }

    @Test(arguments: [true, false])
    func hookCanFinishAGroup(mixed: Bool) throws {
        defer { model.stop() }
        var alerts: [HubAlert] = []
        model.onAlert = { alerts.append($0) }
        let first = try record(mixed ? "cli" : "cli.zsh", .running)
        let last = try record("cli.zsh", .running)
        model.waitForSelection()
        try record(first.source, .succeeded, replacing: first)
        #expect(alerts.isEmpty && model.store.group?.readyCount == 1)
        let done = try record(last.source, .succeeded, replacing: last)
        try model.accept(done)
        #expect(alerts == [.allReady(2)])
    }

    @Test func hookFailureAndGroupedCancellationAreStillReported() throws {
        defer { model.stop() }
        var alerts: [HubAlert] = []
        model.onAlert = { alerts.append($0) }
        let first = try record("cli.zsh", .running)
        let last = try record("cli.zsh", .running)
        model.waitForSelection()
        let failure = try record(first.source, .failed, replacing: first)
        try record(last.source, .cancelled, replacing: last)
        let group = try #require(model.store.group)
        #expect(alerts == [.failed(failure), .groupIncomplete(group, failedJob: nil)])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_DEMO"] == "1"))
    func interactiveShellAndExplicitWrapperThroughPrivateReceiver() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-zsh-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        var alerts: [HubAlert] = []
        model.onAlert = { alerts.append($0) }
        let receiver = HubServer(paths: paths) { job in
            try DispatchQueue.main.sync { try model.accept(job) }
        }
        try receiver.start()
        defer { receiver.stop(); model.stop() }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-dfi"]
        shell.currentDirectoryURL = paths.directory
        shell.environment = [
            "HOME": paths.directory.path, "PATH": "/usr/bin:/bin", "ARRIVE_HOME": paths.directory.path,
            "ARRIVE_CLI": root.appendingPathComponent(".build/debug/arrivectl").path,
            "HOOK": root.appendingPathComponent("Integrations/zsh/arrive.zsh").path
        ]
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        let input = Pipe()
        shell.standardInput = input
        try shell.run()
        defer { if shell.isRunning { shell.terminate() } }
        let script = """
        source "$HOOK"
        sleep 11
        "$ARRIVE_CLI" run sleep 0.2
        arrive-disable
        exit 0

        """
        try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try input.fileHandleForWriting.close()
        // The shell cannot make progress while the Mac is asleep.
        let clock = SuspendingClock()
        let deadline = clock.now.advanced(by: .seconds(17))
        while (shell.isRunning || model.clearable.count < 2) && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(50))
        }
        try #require(!shell.isRunning && shell.terminationStatus == 0)
        #expect(model.visible.count == 2)
        #expect(Set(model.visible.map(\.activity.source)) == ["cli", "cli.zsh"])
        #expect(model.visible.allSatisfy { $0.activity.title == "sleep" && $0.activity.state == .succeeded })
        let explicit = try #require(model.visible.first { $0.activity.source == "cli" })
        #expect(alerts == [.succeeded(explicit.activity)])
    }
}
