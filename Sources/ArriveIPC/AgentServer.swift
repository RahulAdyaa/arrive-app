import Darwin
import Foundation

enum AgentWire {
    static let limit = 4096
    /// A request is shown word for word, so it may be longer than an event.
    static let askLimit = 65_536

    enum Message {
        case event(AgentPacket)
        case claudeUsage(UsageSnapshot)
        case ask(AgentAsk)
    }

    private struct Answer: Codable {
        let v: Int
        let id: UUID
        let allow: Bool
    }

    private struct Report: Codable {
        let usage: UsageSnapshot
        let at: Date
    }

    // Keep the original v1 hook shape. Exactly one payload must be present.
    private struct Frame: Codable {
        let v: Int
        let token: String
        var packet: AgentPacket?
        var claudeUsage: Report?
        var ask: AgentAsk?
    }

    static func encode(_ packet: AgentPacket, token: String) throws -> Data {
        guard packet.valid else { throw HubError.invalidFrame }
        return try encode(Frame(v: 1, token: token, packet: packet))
    }

    static func encode(_ usage: UsageSnapshot, token: String, at: Date = .now) throws -> Data {
        try encode(Frame(v: 1, token: token, claudeUsage: Report(usage: usage, at: at)))
    }

    static func encode(_ ask: AgentAsk, token: String) throws -> Data {
        guard ask.valid else { throw HubError.invalidFrame }
        return try encode(Frame(v: 1, token: token, ask: ask), limit: askLimit)
    }

    static func answer(_ id: UUID, allow: Bool) throws -> Data {
        try JSONEncoder().encode(Answer(v: 1, id: id, allow: allow))
    }

    /// Anything but a complete answer to this very request is no answer.
    static func decodeAnswer(_ data: Data, to id: UUID) -> Bool? {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data),
              answer.v == 1, answer.id == id else { return nil }
        return answer.allow
    }

    private static func encode(_ frame: Frame, limit: Int = limit) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(frame)
        guard data.count <= limit else { throw HubError.invalidFrame }
        return data
    }

    static func decode(_ data: Data, paths: HubPaths) throws -> Message {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard data.count <= askLimit, !data.contains(10),
              let frame = try? decoder.decode(Frame.self, from: data), frame.v == 1,
              data.count <= limit || frame.ask != nil,
              HubPaths.matches(frame.token, expected: try paths.agentToken()) else {
            throw HubError.invalidFrame
        }
        switch (frame.packet, frame.claudeUsage, frame.ask) {
        case (let packet?, nil, nil):
            guard abs(packet.at.timeIntervalSinceNow) < 10, packet.valid else { throw HubError.invalidFrame }
            return .event(packet)
        case (nil, let report?, nil):
            guard abs(report.at.timeIntervalSinceNow) < 10,
                  let current = report.usage.current(at: .now) else { throw HubError.invalidFrame }
            return .claudeUsage(current)
        case (nil, nil, let ask?):
            guard abs(ask.at.timeIntervalSinceNow) < 10, ask.valid else { throw HubError.invalidFrame }
            return .ask(ask)
        default:
            throw HubError.invalidFrame
        }
    }

    static func send(_ frame: Data, paths: HubPaths, before deadline: TimeInterval) throws {
        guard LocalSocket.now < deadline else { throw HubError.timeout }
        let fd = try LocalSocket.connect(to: paths, at: paths.agentSocketPath, before: deadline)
        defer { Darwin.close(fd) }
        try LocalSocket.sendFrame(fd, frame, before: deadline)
    }
}

/// One private endpoint and credential per active profile. Events get nothing
/// back. A request stays connected until its one answer or until its hook
/// goes away. Deliver complete events in order on a serial queue without
/// waiting on a silent peer.
public final class AgentServer: @unchecked Sendable {
    private let paths: HubPaths
    private let receive: @Sendable (AgentPacket) -> Void
    private let onUsage: @Sendable (UsageSnapshot) -> Void
    private let onAsk: @Sendable (AgentAsk) -> Void
    private let onAskEnded: @Sendable (UUID) -> Void
    private let queue = DispatchQueue(label: "arrive.agents.ipc")
    private let key = DispatchSpecificKey<Void>()
    private var endpoint: Endpoint?
    private var listener: DispatchSourceRead?
    private var peers: [UUID: Peer] = [:]

    private final class Peer {
        let source: DispatchSourceRead
        var data = Data()
        /// Set while this peer waits for an answer.
        var ask: UUID?

        init(_ fd: Int32, queue: DispatchQueue) {
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setCancelHandler { Darwin.close(fd) }
        }
    }

    public init(paths: HubPaths, onUsage: @escaping @Sendable (UsageSnapshot) -> Void = { _ in },
                onAsk: @escaping @Sendable (AgentAsk) -> Void = { _ in },
                onAskEnded: @escaping @Sendable (UUID) -> Void = { _ in },
                receive: @escaping @Sendable (AgentPacket) -> Void) {
        self.paths = paths
        self.onUsage = onUsage
        self.onAsk = onAsk
        self.onAskEnded = onAskEnded
        self.receive = receive
        queue.setSpecific(key: key, value: ())
    }

    private func serialized(_ body: () throws -> Void) rethrows {
        if DispatchQueue.getSpecific(key: key) != nil { try body() }
        else { try queue.sync(execute: body) }
    }

    public func start() throws {
        try serialized {
            guard listener == nil else { return }
            let fd = try LocalSocket.make()
            do { endpoint = try Endpoint(paths: paths, fd: fd, service: .agents) }
            catch { Darwin.close(fd); throw error }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptClients(fd) }
            source.setCancelHandler { Darwin.close(fd) }
            listener = source
            source.activate()
        }
    }

    public func stop() {
        serialized {
            listener?.cancel()
            listener = nil
            for peer in peers.values { peer.source.cancel() }
            peers.removeAll()
            endpoint?.release()
            endpoint = nil
        }
    }

    /// True once the hook has the answer. A second call, or one after the
    /// request ended, finds nobody and sends nothing.
    public func answer(_ id: UUID, allow: Bool) -> Bool {
        var sent = false
        serialized {
            guard let (key, peer) = peers.first(where: { $0.value.ask == id }),
                  let frame = try? AgentWire.answer(id, allow: allow) else { return }
            sent = (try? LocalSocket.sendFrame(Int32(peer.source.handle), frame, before: LocalSocket.now + 0.1)) != nil
            remove(key)
        }
        return sent
    }

    /// Leaves the decision to the agent's own prompt.
    public func dismiss(_ id: UUID) {
        serialized { peers.filter { $0.value.ask == id }.keys.forEach(remove) }
    }

    deinit { stop() }

    private func acceptClients(_ fd: Int32) {
        guard listener?.handle == UInt(fd) else { return }
        for _ in 0..<16 {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 { return }
            do {
                guard peers.count < 32 else { throw HubError.disconnected }
                // The hook can exit before accept. Darwin rejects SO_NOSIGPIPE
                // on that socket, even with a complete frame ready to read.
                // Only an answer is ever written. That sets its own option.
                try LocalSocket.configure(client, writes: false)
                try LocalSocket.verifyPeer(client)
                let peer = Peer(client, queue: queue)
                let id = UUID()
                peers[id] = peer
                peer.source.setEventHandler { [weak self] in self?.read(client, id) }
                peer.source.activate()
                queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
                    if self?.peers[id]?.ask == nil { self?.remove(id) }
                }
            } catch { Darwin.close(client) }
        }
    }

    private func remove(_ id: UUID) {
        peers.removeValue(forKey: id)?.source.cancel()
    }

    private func read(_ fd: Int32, _ id: UUID) {
        guard let peer = peers[id] else { return }
        var bytes = [UInt8](repeating: 0, count: 16_384)
        let n = recv(fd, &bytes, bytes.count, 0)
        if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
        if let ask = peer.ask {
            // The hook left, or it said something no hook of ours would.
            remove(id)
            onAskEnded(ask)
            return
        }
        guard n > 0, peer.data.count + n <= AgentWire.askLimit + 1 else { remove(id); return }
        peer.data.append(bytes, count: n)
        guard peer.data.last == 10 else { return }
        peer.data.removeLast()
        let message = try? AgentWire.decode(peer.data, paths: paths)
        peer.data = Data()
        if case .ask(let ask) = message {
            let waiting = peers.values.compactMap(\.ask)
            guard waiting.count < 8, !waiting.contains(ask.id), LocalSocket.ignoreBrokenPipe(fd) else { remove(id); return }
            peer.ask = ask.id
            onAsk(ask)
            return
        }
        remove(id)
        switch message {
        case .event(let packet): receive(packet)
        case .claudeUsage(let usage): onUsage(usage)
        case .ask, nil: break
        }
    }
}
