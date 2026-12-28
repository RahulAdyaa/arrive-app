import Darwin
import Foundation
import HubCore
import Testing
@testable import ArriveIPC

private final class Fixture {
    private let root = URL(fileURLWithPath: "/private/tmp/arrive-ipc-" + UUID().uuidString)
    let paths: HubPaths

    init() throws {
        paths = try HubPaths(directory: root)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func start(_ receive: @escaping (Activity) throws -> Bool = { _ in true }) throws -> HubServer {
        let server = HubServer(paths: paths, onActivity: receive)
        try server.start()
        return server
    }

    func rawClient() throws -> Int32 {
        try LocalSocket.connect(to: paths, before: LocalSocket.now + 1)
    }

    func hello(source: String = "cli", token: String? = nil) throws -> Data {
        let object: [String: Any] = [
            "v": 1, "type": "hello", "source": source, "token": try token ?? paths.token(source)
        ]
        return try JSONSerialization.data(withJSONObject: object)
    }

    func connected() throws -> Int32 {
        let fd = try rawClient()
        do {
            try LocalSocket.sendFrame(fd, hello(), before: LocalSocket.now + 1)
            let reply = try LocalSocket.readReply(fd, before: LocalSocket.now + 1)
            guard reply["type"] as? String == "ready" else { throw HubError.invalidFrame }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }
}

private func snapshot(_ seq: Int = 1, source: String = "cli") -> Activity {
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    return Activity(source: source, id: "b0302be2-d0b4-423f-9f44-59f8c138ae2b", seq: seq, title: "swift",
                    state: .running, startedAt: date, updatedAt: date)
}

private func permissions(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
}

private func expectClosed(_ fd: Int32, within seconds: Double = 1) throws {
    var byte: UInt8 = 0
    var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    try #require(poll(&item, 1, Int32(seconds * 1_000)) == 1)
    let result = recv(fd, &byte, 1, 0)
    #expect(result == 0 || (result == -1 && errno == ECONNRESET))
}

@Test func clockSourcesStayLocalEvenWithAnOldPairing() throws {
    let fixture = try Fixture()
    let server = try fixture.start { _ in Issue.record("Unexpected local source"); return false }
    defer { server.stop() }
    for source in ["arrive.timer", "arrive.alarm", "arrive.future"] {
        #expect(throws: HubError.self) { try fixture.paths.pair(source) }
        let old = fixture.paths.directory.appendingPathComponent(source + ".token")
        let bytes = Data(repeating: 97, count: 64)
        #expect(FileManager.default.createFile(atPath: old.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
        let fd = try fixture.rawClient()
        defer { Darwin.close(fd) }
        try LocalSocket.sendFrame(fd, fixture.hello(source: source), before: LocalSocket.now + 1)
        try expectClosed(fd)
    }
}

@Test func authenticatedRoundTripAndReplay() throws {
    let fixture = try Fixture()
    var store = HubStore()
    let server = try fixture.start { try store.apply($0, now: 0) }
    defer { server.stop() }
    let paths = fixture.paths
    #expect(try permissions(paths.directory.path) == 0o700)
    #expect(try permissions(paths.socketPath) == 0o600)
    #expect(try permissions(paths.directory.appendingPathComponent("cli.token").path) == 0o600)
    let first = HubClient(paths: paths, source: "cli")
    let second = HubClient(paths: paths, source: "cli")
    let applied = try first.send(snapshot())
    let ignored = try second.send(snapshot())
    #expect(applied)
    #expect(!ignored)
    #expect(try second.send(snapshot(4)))
    #expect(try first.send(snapshot(3)) == false)
    #expect(throws: HubError.self) { try first.send(snapshot(5, source: "other")) }
    #expect(throws: HubError.self) { try LocalSocket.verifyPeer(-1) }
    #expect(throws: HubError.self) { try fixture.start() }
}

@Test func credentialsRotateAndRevocationPersistsAcrossRestarts() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let server = try fixture.start()
    defer { server.stop() }
    let unknown = HubClient(paths: paths, source: "external")
    #expect(throws: HubError.self) { try unknown.send(snapshot(source: "external")) }
    try paths.pair("external")
    let different = try paths.token("external") != paths.token("cli")
    #expect(different)
    #expect(try unknown.send(snapshot(source: "external")))
    let idle = try fixture.connected()
    defer { Darwin.close(idle) }
    try paths.pair("cli")
    try expectClosed(idle, within: 2)
    let revoked = try fixture.connected()
    defer { Darwin.close(revoked) }
    try paths.revoke("cli")
    try expectClosed(revoked, within: 2)
    #expect(try unknown.send(snapshot(2, source: "external")))
    server.stop()
    try server.start()
    #expect(throws: HubError.self) { try paths.token("cli") }
    try paths.pair("cli")
    #expect(try HubClient(paths: paths, source: "cli").send(snapshot()))
}

@Test func badCredentialsAndFramingCloseWithoutDispatch() throws {
    let fixture = try Fixture()
    let server = try fixture.start { _ in Issue.record("Dispatched a rejected frame"); return false }
    defer { server.stop() }
    try fixture.paths.pair("other")
    let forged = try fixture.hello(source: "other", token: fixture.paths.token("cli"))
    let unauthorized = try fixture.rawClient()
    defer { Darwin.close(unauthorized) }
    try LocalSocket.sendFrame(unauthorized, forged, before: LocalSocket.now + 1)
    try expectClosed(unauthorized)

    for invalid in [
        Data(#"{"v":2,"type":"activity"}"#.utf8),
        Data(#"{"v":1,"type":"activity","v":1}"#.utf8),
        Data([0xff, 0xfe]),
        Data(repeating: 0x20, count: Wire.maxFrameBytes + 1)
    ] {
        let fd = try fixture.connected()
        defer { Darwin.close(fd) }
        var chunk = invalid
        if chunk.count <= Wire.maxFrameBytes { chunk.append(10) }
        // The stream is nonblocking and may accept a partial frame.
        let deadline = LocalSocket.now + 1
        try chunk.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                try LocalSocket.wait(fd, for: POLLOUT, before: deadline)
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                try #require(n > 0)
                sent += n
            }
        }
        try expectClosed(fd)
    }
}

@Test func invalidActivityIsRecoverableWithoutEchoingInput() throws {
    let fixture = try Fixture()
    let server = try fixture.start { $0 == snapshot() }
    defer { server.stop() }
    let fd = try fixture.connected()
    defer { Darwin.close(fd) }
    let data = try JSONEncoder().encode(snapshot(source: "other"))
    try LocalSocket.sendFrame(fd, data, before: LocalSocket.now + 1)
    let error = try LocalSocket.readReply(fd, before: LocalSocket.now + 1)
    #expect(error["type"] as? String == "error")
    #expect(error["code"] as? String == "invalid_activity")
    #expect(error.count == 3)
    var valid = try JSONEncoder().encode(snapshot())
    valid.append(Data(repeating: 32, count: Wire.maxFrameBytes - valid.count))
    try LocalSocket.sendFrame(fd, valid, before: LocalSocket.now + 1)
    let ack = try LocalSocket.readReply(fd, before: LocalSocket.now + 1)
    #expect(ack["result"] as? String == "applied")
}

@Test func foreignEntriesAreNeverReplaced() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let endpoint = URL(fileURLWithPath: paths.socketPath)
    let sentinel = Data("preserve".utf8)
    try sentinel.write(to: endpoint)
    #expect(throws: HubError.self) { try fixture.start() }
    #expect(try Data(contentsOf: endpoint) == sentinel)
    let token = paths.directory.appendingPathComponent("cli.token")
    try FileManager.default.createSymbolicLink(at: token, withDestinationURL: endpoint)
    #expect(throws: HubError.self) { try paths.pair("cli") }
    #expect(throws: HubError.self) { try paths.revoke("cli") }
    #expect(throws: HubError.self) { try paths.pair("../cli") }
    #expect(try Data(contentsOf: endpoint) == sentinel)
}

@Test func rejectUnsafeDirectoriesAndSymlinks() throws {
    let fixture = try Fixture()
    let parent = fixture.paths.directory
    let link = parent.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: parent)
    #expect(throws: HubError.self) { try HubPaths(directory: link) }
    #expect(throws: HubError.self) { try HubPaths(directory: link.appendingPathComponent("child")) }
    try #require(chmod(parent.path, 0o777) == 0)
    #expect(throws: HubError.self) { try HubPaths(directory: parent) }
    #expect(throws: HubError.self) { try HubPaths(directory: parent.appendingPathComponent("child")) }
    #expect(throws: HubError.self) { try fixture.paths.pair("abc") }
}

@Test func restartAndSafeCleanup() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let server = try fixture.start()
    defer { server.stop() }
    let client = HubClient(paths: paths, source: "cli")
    #expect(try client.send(snapshot()))
    server.stop()
    #expect(throws: HubError.self) { try client.send(snapshot(2)) }
    try server.start()
    #expect(try client.send(snapshot(3)))
    let endpoint = URL(fileURLWithPath: paths.socketPath)
    try FileManager.default.removeItem(at: endpoint)
    try Data("unrelated".utf8).write(to: endpoint)
    server.stop()
    #expect(try Data(contentsOf: endpoint) == Data("unrelated".utf8))
}

@Test func silentSessionDeadlineDoesNotUseWallTime() throws {
    let fd = try LocalSocket.make()
    let session = Session(fd: fd, queue: DispatchQueue(label: "arrive.deadline-test"))
    session.readSource.activate()
    defer { session.readSource.cancel() }
    session.lastFrameAt = 10
    #expect(!session.expired(at: 69.9))
    #expect(session.expired(at: 70))
}

@Test func interruptedPublicationCannotBlockRestart() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let staging = paths.directory.appendingPathComponent("DEADBEEF").path
    let socket = try LocalSocket.make()
    defer { Darwin.close(socket) }
    let didBind = try LocalSocket.at(staging) { Darwin.bind(socket, $0, $1) }
    try #require(didBind == 0)
    // The previous process died between bind and writing its lock.
    let server = try fixture.start()
    defer { server.stop() }
    #expect(try HubClient(paths: paths, source: "cli").send(snapshot()))
    #expect(FileManager.default.fileExists(atPath: staging))
}

@Test func unrelatedSocketWithSameOwnerSurvives() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let socket = try LocalSocket.make()
    defer { Darwin.close(socket) }
    let result = try LocalSocket.at(paths.socketPath) { Darwin.bind(socket, $0, $1) }
    try #require(result == 0)
    try #require(chmod(paths.socketPath, 0o600) == 0)
    let original = try paths.socketIdentity()
    #expect(throws: HubError.self) { try fixture.start() }
    #expect(try paths.socketIdentity() == original)
}

@Test(arguments: [Endpoint.Service.activities, .media, .agents], ["device", "inode", "seconds", "nanoseconds", "malformed"])
func socketRecoveryAfterRemount(service: Endpoint.Service, changed: String) throws {
    for staged in [false, true] {
        let fixture = try Fixture()
        defer { withExtendedLifetime(fixture) {} }
        let paths = fixture.paths
        let published: String
        let lock: String
        switch service {
        case .activities: (published, lock) = (paths.socketPath, "hub.lock")
        case .media: (published, lock) = (paths.mediaSocketPath, "med.lock")
        case .agents: (published, lock) = (paths.agentSocketPath, "agt.lock")
        }
        let stale = staged ? paths.directory.appendingPathComponent("DEADBEEF").path : published
        let fd = try LocalSocket.make()
        let result = try LocalSocket.at(stale) { Darwin.bind(fd, $0, $1) }
        Darwin.close(fd)
        try #require(result == 0)
        try #require(chmod(stale, 0o600) == 0)
        let original = try #require(try paths.socketIdentity(at: stale))
        var fields = original.split(separator: "-").map(String.init)
        try #require(fields.count == 4)
        if original.hasPrefix("-") { fields[0] = "-" + fields[0] }
        switch changed {
        case "device": fields[0] = fields[0] == "-2" ? "1" : "-2"
        case "inode": fields[1] = fields[1] == "1" ? "2" : "1"
        case "seconds": fields[2] = fields[2] == "1" ? "2" : "1"
        case "nanoseconds": fields[3] = fields[3] == "1" ? "2" : "1"
        default: fields[0] = "bogus"
        }
        let lease = try #require(try paths.privateFile(paths.directory.appendingPathComponent(lock).path, create: true))
        try lease.write(contentsOf: Data((fields.joined(separator: "-") + "\nDEADBEEF").utf8))
        try lease.close()

        let next = try LocalSocket.make()
        defer { Darwin.close(next) }
        if !staged && changed != "device" {
            #expect(throws: HubError.self) { try Endpoint(paths: paths, fd: next, service: service) }
            #expect(try paths.socketIdentity(at: stale) == original)
            continue
        }
        let endpoint = try Endpoint(paths: paths, fd: next, service: service)
        defer { endpoint.release() }
        if staged {
            // A replaced staging entry must survive, without blocking a new listener.
            #expect(try paths.socketIdentity(at: stale) == (changed == "device" ? nil : original))
        }
        let client = try LocalSocket.connect(to: paths, at: published, before: LocalSocket.now + 1)
        Darwin.close(client)
    }
}

@Test(arguments: [Endpoint.Service.activities, .media, .agents])
func socketRecoveryRefusesLiveLease(_ service: Endpoint.Service) throws {
    let fixture = try Fixture()
    let fd = try LocalSocket.make()
    defer { Darwin.close(fd) }
    let owner = try Endpoint(paths: fixture.paths, fd: fd, service: service)
    defer { owner.release() }
    let next = try LocalSocket.make()
    defer { Darwin.close(next) }
    #expect(throws: HubError.self) { try Endpoint(paths: fixture.paths, fd: next, service: service) }
}

@Test func recordedStagingSocketRecoveredBeforePublication() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let server = try fixture.start()
    defer { server.stop() }
    let lease = try String(contentsOf: paths.directory.appendingPathComponent("hub.lock"), encoding: .utf8)
    let parts = lease.components(separatedBy: "\n")
    try #require(parts.count == 2)
    #expect(try paths.socketIdentity() == parts[0])
    try #require(parts[1].utf8.count == 8 && parts[1].allSatisfy(\.isHexDigit))
    let staging = paths.directory.appendingPathComponent(parts[1]).path
    // Recreate the exact on-disk state immediately before the publication rename.
    try #require(rename(paths.socketPath, staging) == 0)
    server.stop()
    try #require(try paths.socketIdentity(at: staging) == parts[0])
    try server.start()
    #expect(try paths.socketIdentity(at: staging) == nil)
    #expect(try HubClient(paths: paths, source: "cli").send(snapshot()))
}

@Test(arguments: ["hub.sock", "DEADBEEF", "folder/A", "DEADBEEX", "DEADBEEF\nignored"])
func recoveryRespectsPriorIdentitiesAndRejectsInvalidNames(_ name: String) throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let item = paths.directory.appendingPathComponent(name)
    if name.contains("/") {
        try FileManager.default.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: false)
    }
    let socket = try LocalSocket.make()
    let result = try LocalSocket.at(item.path) { Darwin.bind(socket, $0, $1) }
    Darwin.close(socket)
    try #require(result == 0)
    try #require(chmod(item.path, 0o600) == 0)
    let original = try #require(try paths.socketIdentity(at: item.path))
    let lock = paths.directory.appendingPathComponent("hub.lock").path
    let lease = try #require(try paths.privateFile(lock, create: true))
    // Legacy versions recorded just the identity of hub.sock. For the valid
    // staging name, use a mismatched identity to simulate a replaced socket.
    let record = name == "hub.sock" ? original : (name == "DEADBEEF" ? "other" : original) + "\n" + name
    try lease.write(contentsOf: Data(record.utf8))
    try lease.close()
    let server = try fixture.start()
    defer { server.stop() }
    if name == "hub.sock" {
        #expect(try paths.socketIdentity() != original)
    } else {
        #expect(try paths.socketIdentity(at: item.path) == original)
    }
    #expect(try HubClient(paths: paths, source: "cli").send(snapshot()))
}

@Test func hookIsPairedAndRevokedIndependently() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    let server = try fixture.start()
    defer { server.stop() }
    let hook = TerminalSource.zsh.rawValue
    #expect(try permissions(paths.directory.appendingPathComponent("cli.zsh.token").path) == 0o600)
    let distinct = try paths.token(hook) != paths.token("cli")
    #expect(distinct)
    let observing = HubClient(paths: paths, source: hook)
    #expect(try observing.send(snapshot(source: hook)))
    #expect(throws: HubError.self) { try observing.send(snapshot()) }
    try paths.revoke(hook)
    server.stop()
    try server.start()
    #expect(throws: HubError.self) { try HubClient(paths: paths, source: hook).send(snapshot(source: hook)) }
    #expect(try HubClient(paths: paths, source: "cli").send(snapshot()))
    try paths.pair(hook)
    #expect(try HubClient(paths: paths, source: hook).send(snapshot(source: hook)))
}

@Test func upgradingARevokedSharedTerminalSourceKeepsBothDisabled() throws {
    let fixture = try Fixture()
    let paths = fixture.paths
    try paths.revoke("cli")
    let server = try fixture.start()
    defer { server.stop() }
    #expect(throws: HubError.self) { try paths.token("cli") }
    #expect(throws: HubError.self) { try paths.token("cli.zsh") }
    try paths.pair("cli")
    server.stop()
    try server.start()
    #expect(try HubClient(paths: paths, source: "cli").send(snapshot()))
    #expect(throws: HubError.self) { try paths.token("cli.zsh") }
}
