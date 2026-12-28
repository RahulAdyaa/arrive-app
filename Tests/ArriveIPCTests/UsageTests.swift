import Foundation
import Testing
import os
@testable import ArriveIPC

struct UsageTests {
    @Test func extractsOnlyDocumentedAndFreshWindows() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func sample(_ nested: String) -> UsageSnapshot? {
            ClaudeUsage.extract(Data("{\"rate_limits\":{\(nested)}}".utf8), now: now)
        }
        let five = #""five_hour":{"used_percentage":62.5,"resets_at":1700000123}"#
        let week = #""seven_day":{"used_percentage":75,"resets_at":1700050000}"#
        let both = try #require(sample(five + "," + week))
        #expect(both.fiveHour?.usedPercent == 62.5)
        #expect(both.weekly?.usedPercent == 75)
        #expect(sample(week)?.fiveHour == nil)
        #expect(sample("") == nil)
        for field in ["true", "-1", "101", "null", "\"50\""] {
            let invalid = five.replacingOccurrences(of: "62.5", with: field)
            #expect(sample(invalid) == nil)
            #expect(sample(invalid + "," + week)?.weekly == both.weekly)
        }
        for time in ["1699999999", "1700000000", "1700200000", "1700000000000"] {
            #expect(sample(five.replacingOccurrences(of: "1700000123", with: time)) == nil)
        }
        #expect(ClaudeUsage.extract(Data(repeating: 0, count: 1_048_577)) == nil)
        #expect(UsageWindow(usedPercent: .nan, resetsAt: .now) == nil)
    }

    @Test func usageIsAuthenticatedAndNeverCreatesAnAgent() throws {
        let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
        let paths = try HubPaths(directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let received = OSAllocatedUnfairLock(initialState: [UsageSnapshot]())
        let done = DispatchSemaphore(value: 0)
        let server = AgentServer(paths: paths, onUsage: { sample in
            received.withLock { $0.append(sample) }
            done.signal()
        }) { _ in Issue.record("Usage created a session") }
        try server.start()
        defer { server.stop() }
        let reset = Int(Date().timeIntervalSince1970) + 60
        let input = Data("""
        {"project":"omit-this","rate_limits":{"five_hour":{"used_percentage":41,"resets_at":\(reset)}}}
        """.utf8)
        let usage = try #require(ClaudeUsage.extract(input))
        let key = try paths.agentToken()
        let data = try AgentWire.encode(usage, token: key)
        #expect(!String(decoding: data, as: UTF8.self).contains("omit-this"))
        let stale = try AgentWire.encode(usage, token: key, at: Date() - 30)
        let other = try AgentWire.encode(usage, token: "wrong")
        let event = try AgentWire.encode(AgentPacket(provider: .claude, session: "a", event: "Stop"), token: key)
        var mixed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        mixed["packet"] = (try JSONSerialization.jsonObject(with: event) as? [String: Any])?["packet"]
        for invalid in [stale, other, try JSONSerialization.data(withJSONObject: mixed)] {
            #expect(throws: HubError.self) { try AgentWire.decode(invalid, paths: paths) }
        }
        ClaudeUsage.submit(input, paths: paths)
        #expect(done.wait(timeout: .now() + 1) == .success)
        #expect(received.withLock { $0 } == [usage])
    }
}
