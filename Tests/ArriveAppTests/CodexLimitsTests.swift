import ArriveIPC
import Foundation
import Testing
@testable import Arrive

struct CodexLimitsTests {
    @Test func usesExactDurationsAndOnlyTheCodexBucket() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func parsed(_ input: String) throws -> UsageSnapshot? {
            try JSONDecoder().decode(CodexLimits.Limits.self, from: Data(input.utf8)).snapshot(at: now)
        }
        let short = #"{"usedPercent":69,"windowDurationMins":300,"resetsAt":1700000200}"#
        let long = #"{"usedPercent":85,"windowDurationMins":10080,"resetsAt":1700500000}"#
        let bucket = "{\"primary\":\(long),\"secondary\":\(short)}"
        let legacy = "{\"rateLimits\":\(bucket)}"
        let result = try #require(try parsed(legacy))
        #expect(result.fiveHour?.usedPercent == 69 && result.weekly?.usedPercent == 85)
        let mapped = "{\"rateLimitsByLimitId\":{\"codex\":\(bucket)}}"
        #expect(try parsed(mapped) == result)
        #expect(try parsed(mapped.replacingOccurrences(of: "codex", with: "other")) == nil)
        #expect(try parsed("{\"rateLimitsByLimitId\":{},\"rateLimits\":\(bucket)}") == nil)
        #expect(try parsed("{\"rateLimits\":{\"primary\":\(short),\"secondary\":\(short)}}") == nil)
        for entry in [short.replacingOccurrences(of: "300", with: "15"),
                      short.replacingOccurrences(of: "69", with: "102"),
                      short.replacingOccurrences(of: "1700000200", with: "1700000000"),
                      short.replacingOccurrences(of: "1700000200", with: "1700000200000")] {
            #expect(try parsed("{\"rateLimits\":{\"primary\":\(entry)}}") == nil)
        }
    }

    @Test func fakeStdioServerChecksHandshakeAndTimeout() async throws {
        let dir = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sample")
        func script(_ body: String) throws {
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let reset = Int(Date().timeIntervalSince1970) + 3600
        try script("""
        test "$*" = "app-server --listen stdio://" || exit 1
        read -r first
        case "$first" in *initialize*) ;; *) exit 1 ;; esac
        echo '{"id":1,"result":{}}'
        read -r second
        case "$second" in *initialized*) ;; *) exit 1 ;; esac
        read -r third
        case "$third" in *account/rateLimits/read*) ;; *) exit 1 ;; esac
        echo '{"method":"progress"}'
        echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":61,"windowDurationMins":300,"resetsAt":\(reset)}}}}'
        """)
        let report = await CodexLimits.read(executable: url, home: dir.path, timeout: 2)
        #expect(report?.fiveHour?.usedPercent == 61)
        try script("echo '{\"id\":1,\"error\":{}}'")
        #expect(await CodexLimits.read(executable: url, home: dir.path, timeout: 1) == nil)
        try script("exec /bin/sleep 8")
        let start = ProcessInfo.processInfo.systemUptime
        #expect(await CodexLimits.read(executable: url, home: dir.path, timeout: 0.1) == nil)
        let request = Task { await CodexLimits.read(executable: url, home: dir.path, timeout: 5) }
        try await Task.sleep(for: .milliseconds(70))
        request.cancel()
        #expect(await request.value == nil)
        #expect(ProcessInfo.processInfo.systemUptime - start < 2)
    }
}
