import ArriveIPC
import Darwin
import Foundation
import Testing
import os
@testable import ArriveMediaHost

/// Native messaging over pipes. Each child uses a new media socket and
/// pairing under the test directory. No browser, UI or real profile.
private final class MediaPort {
    let process = Process()
    let input = Pipe()
    let output = Pipe()

    init(paths: HubPaths, origin: String = MediaHost.origin) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let configured = ProcessInfo.processInfo.environment["ARRIVE_TEST_MEDIA_HOST"]
        process.executableURL = configured.map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent(".build/debug/ArriveMediaHost")
        process.arguments = [origin]
        process.environment = ["ARRIVE_HOME": paths.directory.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    deinit { if process.isRunning { process.terminate() } }

    func bytes(_ data: Data) throws { try input.fileHandleForWriting.write(contentsOf: data) }

    func send(_ frame: MediaFrame) throws {
        let data = try MediaWire.encode(frame)
        let size = withUnsafeBytes(of: UInt32(data.count)) { Data($0) }
        try bytes(size.prefix(1))
        try bytes(size.dropFirst() + data)
    }

    func command() throws -> MediaFrame {
        let fd = output.fileHandleForReading.fileDescriptor
        var message = MediaInput()
        var bytes = [UInt8](repeating: 0, count: 4096)
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var frame: MediaFrame?
        while frame == nil {
            guard poll(&item, 1, 2_000) == 1 else { throw HubError.timeout }
            let count = read(fd, &bytes, bytes.count)
            guard count > 0 else { throw HubError.disconnected }
            try message.feed(bytes.prefix(count)) { data, _ in
                try #require(frame == nil)
                frame = try MediaWire.decode(data, direction: .toWorker)
            }
        }
        return try #require(frame)
    }

    func expectExit(success: Bool = false) async throws {
        let until = ContinuousClock.now + .seconds(3)
        while process.isRunning && .now < until { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        #expect((process.terminationStatus == 0) == success)
        let extra = try output.fileHandleForReading.readToEnd()
        #expect((extra?.count ?? 0) == 0)
    }
}

@Test func mediaNativeFramesAllowSplitPacketsAndRejectInvalidLengths() throws {
    var input = MediaInput()
    let data = Data(repeating: 42, count: MediaWire.maxFrameBytes)
    let packet = withUnsafeBytes(of: UInt32(data.count)) { Data($0) } + data
    var delivered = 0
    for byte in packet + packet {
        try input.feed([byte][...]) { payload, _ in
            #expect(payload == data)
            delivered += 1
        }
    }
    #expect(delivered == 2)
    #expect(input.started == nil)
    for n in [UInt32(0), 4097, .max] {
        var bad = MediaInput()
        let header = withUnsafeBytes(of: n) { Array($0) }
        #expect(throws: HubError.self) {
            try bad.feed(header[...]) { _, _ in Issue.record("Unexpected packet") }
        }
    }
}

@Test func mediaNativePortRoundTripAndDisconnect() async throws {
    let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-media-port-" + UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: paths.directory) }
    let events = OSAllocatedUnfairLock(initialState: [(UUID, MediaFrame?)]())
    let server = MediaServer(paths: paths) { id, frame, _ in events.withLock { $0.append((id, frame)) } }
    try server.start()
    defer { server.stop() }
    try paths.pair("chrome.media")
    try await MediaPort(paths: paths).expectExit()
    try paths.pairMedia()
    try await MediaPort(paths: paths, origin: MediaHost.origin + "other").expectExit()
    let port = try MediaPort(paths: paths)
    let id = String(repeating: "a", count: 32)
    let snapshot = MediaFrame.snapshot(.init(id: id, seq: 1, site: .youtubeMusic, state: .playing,
                                             ageMs: 3000, artist: "L.A.N.T.E.R.N.", controls: [.pause]))
    try port.send(snapshot)
    let deadline = ContinuousClock.now + .seconds(2)
    while events.withLock({ $0.isEmpty }) && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let first = try #require(events.withLock { $0.first })
    #expect(first.1 == snapshot)
    let approved = MediaCommand(id: id, seq: 1, request: 2, action: .pause)
    server.send(approved, to: UUID())
    server.send(.init(id: id, seq: 2, request: 1, action: .pause), to: first.0)
    server.send(approved, to: first.0)
    server.send(approved, to: first.0)
    #expect(try port.command() == .command(approved))
    let result = MediaFrame.result(.init(id: id, seq: 1, request: 2, status: .ok))
    try port.send(result)
    try port.send(.clear(id: id, seq: 2))
    try port.input.fileHandleForWriting.close()
    try await port.expectExit(success: true)
    let end = ContinuousClock.now + .seconds(2)
    while events.withLock({ $0.count < 4 }) && .now < end { try await Task.sleep(for: .milliseconds(5)) }
    #expect(events.withLock { $0.allSatisfy { $0.0 == first.0 } })
    let frames = events.withLock { $0.map { $0.1 } }
    #expect(frames == [snapshot, result, .clear(id: id, seq: 2), nil])
}

@Test func mediaNativePortRejectsTruncationAndSocketOnlyFrames() async throws {
    let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-media-port-" + UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: paths.directory) }
    let server = MediaServer(paths: paths) { _, frame, _ in
        if frame != nil { Issue.record("Unexpected payload") }
    }
    try server.start()
    defer { server.stop() }
    try paths.pairMedia()
    let short = try MediaPort(paths: paths)
    try short.bytes(Data([10, 0]))
    try short.input.fileHandleForWriting.close()
    try await short.expectExit()
    let wrong = try MediaPort(paths: paths)
    let ready = Data(#"{"v":1,"type":"ready","source":"chrome.media"}"#.utf8)
    try wrong.bytes(withUnsafeBytes(of: UInt32(ready.count)) { Data($0) } + ready)
    try await wrong.expectExit()
}
