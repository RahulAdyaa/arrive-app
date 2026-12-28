import ArriveIPC
import Darwin
import Foundation
import HubCore
import Testing
import os
@testable import ArriveChromeHost

/// A pair of pipes in place of Chrome. Only the child's ARRIVE_HOME is
/// redirected, and the socket, credentials and receiver are all real.
private final class NativePort {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(paths: HubPaths, origin: String = NativeHost.origin) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let host = ProcessInfo.processInfo.environment["ARRIVE_TEST_CHROME_HOST"]
        process.executableURL = host.map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent(".build/debug/ArriveChromeHost")
        process.arguments = [origin]
        process.environment = ["ARRIVE_HOME": paths.directory.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    func send(_ data: Data) throws {
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func close() throws { try input.fileHandleForWriting.close() }

    private func readBytes(_ count: Int) throws -> Data {
        var data = Data()
        let fd = output.fileHandleForReading.fileDescriptor
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while data.count < count {
            guard poll(&item, 1, 3000) == 1 else { throw HubError.timeout }
            var bytes = [UInt8](repeating: 0, count: count - data.count)
            let n = read(fd, &bytes, bytes.count)
            guard n > 0 else { throw HubError.disconnected }
            data.append(bytes, count: n)
        }
        return data
    }

    func message() throws -> [String: Any] {
        let length = try readBytes(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        try #require((1...Wire.maxFrameBytes).contains(length))
        return try Wire.checkFrame(readBytes(length))
    }

    func expectExit(success: Bool) async throws {
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while process.isRunning && .now < timeout { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        #expect((process.terminationStatus == 0) == success)
        let extra = try output.fileHandleForReading.readToEnd()
        #expect((extra?.count ?? 0) == 0)
    }
}

@Test func hostRequiresOriginAndPairingAndForwardsOnlyApprovedReveals() async throws {
    let root = URL(fileURLWithPath: "/private/tmp/arrive-host-" + UUID().uuidString)
    let paths = try HubPaths(directory: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID().uuidString.lowercased()
    let key = ActivityKey(source: "chrome.downloads", id: id)
    let now = Int(Date().timeIntervalSince1970 * 1_000)
    let frame = try NativeFrames.encode([
        "v": 1, "type": "download", "id": id, "seq": 5, "startedAt": now - 500,
        "updatedAt": now, "endedAt": now - 100, "fileName": "Example.pdf",
        "state": "complete", "bytesReceived": 100, "totalBytes": 100,
        "eta": NSNull(), "paused": false, "canResume": false, "cancelled": false, "exists": true
    ])
    let hidden = OSAllocatedUnfairLock(initialState: false)
    let received = OSAllocatedUnfairLock<Activity?>(initialState: nil)
    var store = HubStore()
    let server = HubServer(paths: paths, onReveal: { offered, seq, available in
        if offered == key && seq == 5 && !available { hidden.withLock { $0 = true } }
    }) { activity in
        received.withLock { $0 = activity }
        return try store.apply(activity, now: 0)
    }
    try server.start()
    defer { server.stop() }
    let unpaired = try NativePort(paths: paths)
    try unpaired.send(frame)
    try await unpaired.expectExit(success: false)
    try paths.pair(key.source)
    let wrong = try NativePort(paths: paths, origin: NativeHost.origin + "other")
    try wrong.close()
    try await wrong.expectExit(success: false)
    let truncated = try NativePort(paths: paths)
    try truncated.send(frame.prefix(5))
    try truncated.close()
    try await truncated.expectExit(success: false)

    let port = try NativePort(paths: paths)
    try port.send(frame.prefix(2))
    try port.send(frame.dropFirst(2))
    let ack = try port.message()
    #expect(Set(ack.keys) == ["v", "type", "id", "seq", "result"])
    #expect(ack["type"] as? String == "ack" && ack["result"] as? String == "applied")
    #expect(ack["id"] as? String == id && ack["seq"] as? Int == 5)
    let job = try #require(received.withLock { $0 })
    #expect(job.title == "Example.pdf")
    #expect(job.download == DownloadInfo(isLarge: false, endedAt: Date(timeIntervalSince1970: Double(now - 100) / 1_000), total: 100, received: 100))

    // Keep a native frame incomplete while the hub invokes the prior offer.
    try port.send(frame.prefix(6))
    server.reveal(key, seq: 4)
    server.reveal(key, seq: 5)
    let invoke = try port.message()
    #expect(Set(invoke.keys) == ["v", "type", "id", "seq", "kind"])
    #expect(invoke["type"] as? String == "invoke" && invoke["kind"] as? String == "revealInFinder")
    #expect(invoke["id"] as? String == id && invoke["seq"] as? Int == 5)
    try port.send(frame.dropFirst(6))
    let replay = try port.message()
    #expect(replay["result"] as? String == "ignored")
    try port.close()
    try await port.expectExit(success: true)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !hidden.withLock({ $0 }) && .now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(hidden.withLock { $0 })
}
