import Darwin
import Foundation
import HubCore
import Testing
import os
@testable import ArriveIPC

private let firstID = String(repeating: "a", count: 32)
private let secondID = String(repeating: "b", count: 32)

private func observation(_ seq: Int = 1, id: String = firstID) -> MediaFrame {
    .snapshot(.init(id: id, seq: seq, site: .youtube, state: .playing,
                    ageMs: 1_500, title: "Evening Trains", controls: [.pause]))
}

private func command(_ request: Int, seq: Int = 1, id: String = firstID, action: MediaAction = .pause) -> MediaFrame {
    .command(.init(id: id, seq: seq, request: request, action: action))
}

private func result(_ request: Int, seq: Int = 1, id: String = firstID) -> MediaFrame {
    .result(.init(id: id, seq: seq, request: request, status: .ok))
}

@Test func mediaStreamChecksSequenceAndOutstandingCommandsAgainstTheLiveRoute() throws {
    let now = ContinuousClock.now
    var stream = MediaStream()
    #expect(throws: HubError.self) { try stream.accept(observation(3), at: now) }
    #expect(try stream.accept(observation(), at: now))
    #expect(try !stream.accept(observation(), at: now))
    #expect(try !stream.accept(command(1, action: .play), at: now))
    #expect(try stream.accept(command(2), at: now))
    #expect(try !stream.accept(command(3), at: now))
    #expect(try !stream.accept(result(2, id: secondID), at: now))
    #expect(try stream.accept(result(2), at: now))
    #expect(try !stream.accept(command(2), at: now))
    #expect(try stream.accept(observation(4, id: secondID), at: now))
    #expect(try !stream.accept(command(4), at: now))
    #expect(try stream.accept(.clear(id: firstID, seq: 5), at: now))
    #expect(try stream.accept(command(5, seq: 4, id: secondID), at: now))
    #expect(try !stream.accept(result(5, seq: 4, id: secondID), at: now + .seconds(2)))
    #expect(try !stream.accept(command(6, seq: 4, id: secondID), at: now + .seconds(4)))
    #expect(throws: HubError.self) {
        try stream.accept(observation(6, id: secondID), at: now + .seconds(4))
    }
}

@Test func mediaRateLimitsBurstAndFractionalRefill() throws {
    var bucket = MediaBudget()
    let start = ContinuousClock.now
    for _ in 0..<10 { try bucket.take(at: start) }
    #expect(throws: HubError.self) { try bucket.take(at: start + .milliseconds(99)) }
    try bucket.take(at: start + .milliseconds(100))
    #expect(throws: HubError.self) { try bucket.take(at: start + .milliseconds(101)) }
    for _ in 0..<10 { try bucket.take(at: start + .seconds(3)) }
    #expect(throws: HubError.self) { try bucket.take(at: start + .seconds(3)) }
}

private final class MediaFixture {
    let paths: HubPaths
    let server: MediaServer
    let events = OSAllocatedUnfairLock(initialState: [(UUID, MediaFrame?)]())

    init() throws {
        let root = URL(fileURLWithPath: "/private/tmp/arrive-media-" + UUID().uuidString)
        paths = try HubPaths(directory: root)
        server = MediaServer(paths: paths) { [events] id, frame, _ in events.withLock { $0.append((id, frame)) } }
        try server.start()
    }

    deinit {
        server.stop()
        try? FileManager.default.removeItem(at: paths.directory)
    }

    func connect() throws -> Int32 {
        try LocalSocket.connect(to: paths, at: paths.mediaSocketPath, before: LocalSocket.now + 1)
    }

    func send(_ fd: Int32, _ data: Data) throws {
        try LocalSocket.sendFrame(fd, data, before: LocalSocket.now + 1)
    }

    func closed(_ fd: Int32) throws {
        try LocalSocket.wait(fd, for: POLLIN, before: LocalSocket.now + 2)
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, 0)
        #expect(n == 0 || (n == -1 && errno == ECONNRESET))
    }

    func reject(_ data: Data) throws {
        let fd = try connect()
        defer { Darwin.close(fd) }
        try send(fd, data)
        try closed(fd)
    }
}

@Test func mediaSocketAndCredentialsAreIndependentOfActivities() throws {
    let fixture = try MediaFixture()
    let paths = fixture.paths
    let other = MediaServer(paths: paths) { _, _, _ in }
    #expect(throws: HubError.self) { try other.start() }
    #expect(throws: HubError.self) { try paths.token("cli") }
    try paths.pair("chrome.media")
    #expect(throws: HubError.self) { try paths.mediaToken() }
    try paths.pairMedia()
    for name in ["media-v1.key", "med.lock", "med.sock"] {
        let path = paths.directory.appendingPathComponent(name).path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    let hub = HubServer(paths: paths) { _ in Issue.record("Unexpected activity"); return false }
    try hub.start()
    defer { hub.stop() }
    try fixture.reject(MediaHandshake.hello(paths.token("chrome.media")))
    try fixture.reject(MediaWire.encode(observation()))
    try fixture.reject(Data())
    let fd = try LocalSocket.connect(to: paths, before: LocalSocket.now + 1)
    defer { Darwin.close(fd) }
    try fixture.send(fd, MediaHandshake.hello(paths.mediaToken()))
    try fixture.closed(fd)
    let client = try MediaClient(paths: paths)
    try paths.revoke("chrome.media")
    try client.forward(MediaWire.encode(observation()), receivedAt: .now)
    try paths.pairMedia()
    try fixture.closed(client.descriptor)
    let second = try MediaClient(paths: paths)
    try paths.revokeMedia()
    try fixture.closed(second.descriptor)
    #expect(throws: HubError.self) { try MediaClient(paths: paths) }
    #expect(try paths.socketIdentity() != nil)
    fixture.server.stop()
    #expect(try paths.socketIdentity(at: paths.mediaSocketPath) == nil)
    #expect(try paths.socketIdentity() != nil)
}

@Test func mediaInvalidFramesAndFloodsDisconnectOnlyTheirOrigin() throws {
    let fixture = try MediaFixture()
    try fixture.paths.pairMedia()
    let good = try MediaClient(paths: fixture.paths)
    for invalid in [Data(), Data(repeating: 32, count: 4097), Data([0xff]),
                    try MediaWire.encode(command(1)), try MediaWire.encode(observation(2)),
                    Data(#"{"type":"activity","v":1,"source":"chrome.media"}"#.utf8)] {
        let client = try MediaClient(paths: fixture.paths)
        try fixture.send(client.descriptor, invalid)
        try fixture.closed(client.descriptor)
    }
    let flood = try MediaClient(paths: fixture.paths)
    let duplicate = try MediaWire.encode(observation())
    var burst = Data()
    for _ in 1...11 { burst.append(duplicate); burst.append(10) }
    try burst.withUnsafeBytes { bytes in
        let written = Darwin.send(flood.descriptor, bytes.baseAddress!, bytes.count, 0)
        try #require(written == bytes.count)
    }
    try fixture.closed(flood.descriptor)
    try good.forward(MediaWire.encode(observation(id: secondID)), receivedAt: .now)
    let deadline = LocalSocket.now + 1
    while fixture.events.withLock({ $0.last?.1?.id }) != secondID, LocalSocket.now < deadline { usleep(1000) }
    #expect(fixture.events.withLock { $0.last?.1 } == observation(id: secondID))
    let same = fixture.events.withLock { $0.compactMap { $0.1 }.filter { $0.id == firstID }.count }
    #expect(same == 1)
}

@Test func mediaIncompleteAndStaleObservationsNeverReachTheCard() throws {
    let fixture = try MediaFixture()
    try fixture.paths.pairMedia()
    let client = try MediaClient(paths: fixture.paths)
    let stale = ContinuousClock.now - .milliseconds(501)
    #expect(throws: HubError.self) {
        try client.forward(MediaWire.encode(observation()), receivedAt: stale)
    }
    let partial = Data(#"{"v":1"#.utf8)
    try partial.withUnsafeBytes { bytes in
        let written = Darwin.send(client.descriptor, bytes.baseAddress!, bytes.count, 0)
        try #require(written == bytes.count)
    }
    try fixture.closed(client.descriptor)
    #expect(fixture.events.withLock { $0.compactMap { $0.1 }.isEmpty })
}

@Test func mediaHandshakeIsStrictAndNeverAcceptsUntrustedPaths() throws {
    let fixture = try MediaFixture()
    let paths = fixture.paths
    try paths.pairMedia()
    let token = try paths.mediaToken()
    let extra: [String: Any] = ["type": "hello", "v": 1, "source": "chrome.media", "token": token, "name": "extra"]
    try fixture.reject(JSONSerialization.data(withJSONObject: extra))
    try fixture.reject(Data(#"{"type":"hello","v":1,"v":1,"source":"chrome.media","token":"\#(token)"}"#.utf8))
    try fixture.reject(Data(#"{"type":"hello","v":true,"source":"chrome.media","token":"\#(token)"}"#.utf8))
    let key = paths.directory.appendingPathComponent("media-v1.key")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key.path)
    #expect(throws: HubError.self) { try paths.pairMedia() }
    #expect(throws: HubError.self) { try MediaClient(paths: paths) }
    try FileManager.default.removeItem(at: key)
    try FileManager.default.createSymbolicLink(at: key, withDestinationURL: paths.directory.appendingPathComponent("med.lock"))
    #expect(throws: HubError.self) { try paths.revokeMedia() }
}
