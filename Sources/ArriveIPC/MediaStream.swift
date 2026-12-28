import Darwin
import Foundation
import HubCore

/// The handshake exists only on the private socket. Nothing here is a
/// native message, and even a paired activity producer has no media key.
enum MediaHandshake {
    static let limit = MediaWire.maxFrameBytes
    private static let source = "chrome.media"
    static let ready = Data(#"{"v":1,"type":"ready","source":"chrome.media"}"#.utf8)

    static func hello(_ token: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["v": 1, "source": source, "type": "hello", "token": token])
    }

    static func validate(_ data: Data, type: String) throws -> [String: Any] {
        guard data.count <= limit else { throw HubError.invalidFrame }
        let object = try Wire.checkFrame(data)
        guard object["source"] as? String == source, object["type"] as? String == type,
              object.count == (type == "hello" ? 4 : 3) else { throw HubError.invalidFrame }
        return object
    }

    static func authenticate(_ data: Data, in paths: HubPaths) throws -> String {
        let hello = try validate(data, type: "hello")
        guard let token = hello["token"] as? String,
              HubPaths.matches(token, expected: try? paths.mediaToken()) else { throw HubError.notPaired }
        return token
    }
}

/// Ten immediately, then one per 100 ms. Account for stale frames too.
struct MediaBudget {
    private var next: ContinuousClock.Instant?

    mutating func take(at now: ContinuousClock.Instant) throws {
        let end = max(next ?? now, now) + .milliseconds(100)
        guard end <= now + .seconds(1) else { throw HubError.invalidFrame }
        next = end
    }
}

/// Used at both ends of the bridge. Keep only the fields needed to decide
/// if a command still belongs to the live route, never a title or artist.
struct MediaStream {
    private var inbound = MediaBudget()
    private var outbound = MediaBudget()
    private var lastSequence = 0
    private var lastRequest = 0
    private var route: (id: String, seq: Int, controls: [MediaAction], expires: ContinuousClock.Instant)?
    private var pending: (command: MediaCommand, expires: ContinuousClock.Instant)?

    func expired(at now: ContinuousClock.Instant) -> Bool {
        route.map { now >= $0.expires } ?? false
    }

    mutating func accept(_ frame: MediaFrame, at now: ContinuousClock.Instant) throws -> Bool {
        switch frame {
        case .command(let command):
            try outbound.take(at: now)
            guard command.request > lastRequest else { return false }
            lastRequest = command.request
            guard let route, route.id == command.id, route.seq == command.seq,
                  route.controls.contains(command.action), now < route.expires,
                  pending.map({ now >= $0.expires }) ?? true else { return false }
            pending = (command, now + .seconds(2))
        case .result(let result):
            try inbound.take(at: now)
            guard !expired(at: now), let sent = pending, sent.command.request == result.request,
                  sent.command.seq == result.seq, sent.command.id == result.id,
                  now < sent.expires else { return false }
            pending = nil
        case .clear, .snapshot:
            try inbound.take(at: now)
            // After a freeze or sleep the worker must establish a fresh
            // port. A queued heartbeat can never resurrect an expired ID.
            guard !expired(at: now) else { throw HubError.timeout }
            guard frame.seq > lastSequence else { return false }
            guard lastSequence != 0 || frame.seq == 1 else { throw HubError.invalidFrame }
            lastSequence = frame.seq
            if case .snapshot(let update) = frame {
                if route?.id != update.id { pending = nil }
                route = (update.id, update.seq, update.controls, now + .seconds(4))
            } else if route?.id == frame.id {
                route = nil
                pending = nil
            }
        }
        return true
    }
}

/// A single native port owns a single authenticated socket. Never reconnect
/// or replay an observation after losing that port. Chrome starts a fresh
/// connection and route after its next independent observation.
package final class MediaClient {
    package let descriptor: Int32
    private var stream = MediaStream()

    package init(paths: HubPaths) throws {
        let deadline = LocalSocket.now + 0.35
        let fd = try LocalSocket.connect(to: paths, at: paths.mediaSocketPath, before: deadline)
        do {
            let hello = try MediaHandshake.hello(paths.mediaToken())
            try LocalSocket.sendFrame(fd, hello, before: deadline)
            let ready = try LocalSocket.readLine(fd, limit: MediaHandshake.limit, before: deadline)
            _ = try MediaHandshake.validate(ready, type: "ready")
            descriptor = fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    deinit { Darwin.close(descriptor) }

    package func forward(_ data: Data, receivedAt start: ContinuousClock.Instant) throws {
        let frame = try MediaWire.decode(data, direction: .toApp)
        guard try stream.accept(frame, at: start) else { return }
        let encoded = try MediaWire.encode(frame)
        guard ContinuousClock.now < start + .milliseconds(450) else { throw HubError.timeout }
        try LocalSocket.sendFrame(descriptor, encoded, before: LocalSocket.now + 0.05)
    }

    package func readCommand() throws -> Data? {
        let data = try LocalSocket.readLine(descriptor, limit: MediaHandshake.limit, before: LocalSocket.now + 0.1)
        let frame = try MediaWire.decode(data, direction: .toWorker)
        guard try stream.accept(frame, at: .now) else { return nil }
        return try MediaWire.encode(frame)
    }
}
