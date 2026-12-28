import Darwin
import Foundation
import HubCore
import Testing
@testable import ArriveIPC

struct JobOriginTests {
    @Test func theNearestAppAboveAProcessIsItsOrigin() {
        let mine = getpid(), parent = getppid()
        #expect(JobOrigin.of(mine) { $0 == parent ? "made.up" : nil }?.pid == parent)
        #expect(JobOrigin.of(mine) { _ in "" }?.pid == mine)
        #expect(JobOrigin.of(mine) { _ in nil } == nil)
        #expect(JobOrigin.of(0) { _ in "x" } == nil)
    }

    /// The peer here is this very test, so whatever is above it decides. Only
    /// the order and the number of the calls are certain.
    @Test func theServerNamesTheOriginOnceAndBeforeTheActivity() throws {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-origin-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let lock = NSLock()
        var calls: [String] = [], origins: [JobOrigin] = []
        let server = HubServer(paths: paths, onOrigin: { _, origin in
            lock.withLock { calls.append("origin"); origins.append(origin) }
        }) { _ in lock.withLock { calls.append("activity") }; return true }
        try server.start()
        defer { server.stop() }
        let client = HubClient(paths: paths, source: "cli")
        defer { client.close() }
        let id = UUID().uuidString.lowercased(), now = Date()
        for seq in 1...2 {
            try client.send(Activity(source: "cli", id: id, seq: seq, title: "make", state: .running, startedAt: now, updatedAt: now))
        }
        let expected = JobOrigin.of(getpid())
        lock.withLock {
            #expect(calls == (expected == nil ? [] : ["origin"]) + ["activity", "activity"])
            #expect(origins == (expected.map { [$0] } ?? []))
        }
    }
}
