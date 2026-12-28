import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// Exercise each sample as a separate process against its own paired hub.
@MainActor
struct ExampleProducerTests {
    enum Example: String, CaseIterable {
        case bash, python, node

        var script: String {
            switch self {
            case .bash: "bash.sh"
            case .python: "python.py"
            case .node: "node.mjs"
            }
        }

        func interpreter() throws -> URL {
            switch self {
            case .bash: return URL(fileURLWithPath: "/bin/bash")
            case .python: return URL(fileURLWithPath: "/usr/bin/python3")
            case .node:
                let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
                let candidates = path.split(separator: ":").filter { $0.hasPrefix("/") }
                    .map { URL(fileURLWithPath: String($0)).appendingPathComponent("node") }
                return try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
                                    "Install Node.js or put its binary on PATH to exercise the Node example.")
            }
        }
    }

    @Test(arguments: Example.allCases)
    func succeedsWithHeartbeats(_ example: Example) async throws {
        try await run(example, outcome: .succeeded, exitCode: 0)
    }

    @Test(arguments: Example.allCases)
    func reportsFailure(_ example: Example) async throws {
        try await run(example, outcome: .failed, exitCode: 1)
    }

    @Test(arguments: Example.allCases)
    func interruptCancelsAndExits(_ example: Example) async throws {
        try await run(example, outcome: .cancelled, exitCode: 130)
    }

    private func run(_ example: Example, outcome: ActivityState, exitCode: Int32) async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let cli = environment["ARRIVE_TEST_ETA_CLI"] ?? root.appendingPathComponent(".build/debug/arrivectl").path
        try #require(cli.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: cli))
        let source = "example." + example.rawValue
        let suite = "arrive-example-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        try paths.pair(source)

        let model = HubModel(defaults: defaults)
        let render = example == .python && outcome == .succeeded && environment["ARRIVE_TEST_Q5"] != nil
        var preview: (NotchPeek, Summary, Date)?
        var frames: [Activity] = []
        var invalidRetry = false
        let server = HubServer(paths: paths) { job in
            try DispatchQueue.main.sync {
                guard try model.accept(job) else {
                    // Ctrl-C can hit a publisher after delivery but before its
                    // acknowledgment. v1 permits retrying the identical frame.
                    if frames.last != job { invalidRetry = true }
                    return false
                }
                frames.append(job)
                if render, job.state == .running, job.progress == 0.5 {
                    // Render after the final acknowledgment, outside the socket's deadline.
                    preview = (NotchPeek(model: model), Summary(model), job.updatedAt)
                }
                return true
            }
        }
        try server.start()
        defer { server.stop(); model.stop() }

        let child = Process()
        child.executableURL = try example.interpreter()
        let script = root.appendingPathComponent("Integrations/examples/" + example.script)
        child.arguments = [script.path] + (render ? [] : ["--fast"]) + (outcome == .failed ? ["--fail"] : [])
        child.currentDirectoryURL = paths.directory
        child.environment = [
            "ARRIVE_HOME": paths.directory.path, "ARRIVE_CLI": cli,
            "HOME": paths.directory.path, "PATH": "/usr/bin:/bin"
        ]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate() } }

        let deadline = ContinuousClock.now.advanced(by: .seconds(render ? 25 : 15))
        var interrupted = false
        while child.isRunning && .now < deadline {
            if outcome == .cancelled && !interrupted && !frames.isEmpty {
                child.interrupt()
                interrupted = true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        if child.isRunning {
            Issue.record("Example timed out after \(frames.count) snapshots")
            child.terminate()
            // Keep the temporary receiver alive while a TERM handler finishes.
            let grace = ContinuousClock.now.advanced(by: .seconds(2))
            while child.isRunning && .now < grace { try await Task.sleep(for: .milliseconds(20)) }
            return
        }
        #expect(child.terminationReason == .exit)
        #expect(child.terminationStatus == exitCode)
        #expect(interrupted == (outcome == .cancelled))
        #expect(!invalidRetry)
        try #require(frames.count >= 2)
        let first = frames[0]
        #expect(first.source == source && first.progress == 0)
        #expect(frames.allSatisfy { $0.key == first.key && $0.startedAt == first.startedAt })
        #expect(frames.map(\.seq) == Array(1...frames.count))
        #expect(frames.dropLast().allSatisfy { $0.state == .running })
        #expect(frames.last?.state == outcome)
        #expect(model.active.isEmpty && model.visible.count == 1)
        if outcome != .cancelled {
            let progress = frames.dropLast().compactMap(\.progress)
            #expect(progress.starts(with: [0, 0])) // Same work count, fresh sequence.
            #expect(progress.contains { $0 > 0 && $0 < 1 })
        }
        if outcome == .succeeded { #expect(frames.last?.progress == 1) }
        if render {
            _ = NSApplication.shared
            let (peek, summary, date) = try #require(preview)
            try PeekCardRenderTests().render(peek, summary: summary, dark: true, name: "example-python",
                                             date: date, outputKey: "ARRIVE_TEST_Q5")
        }
    }
}
