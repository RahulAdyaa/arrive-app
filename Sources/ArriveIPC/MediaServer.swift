import Darwin
import Foundation

/// Ordered media delivery off the main thread. A UUID names one connection
/// for its entire lifetime, even when the kernel immediately reuses an fd.
/// A nil frame invalidates all state for that connection.
public final class MediaServer: @unchecked Sendable {
    public typealias Handler = @Sendable (UUID, MediaFrame?, ContinuousClock.Instant) -> Void

    private let paths: HubPaths
    private let onFrame: Handler
    private let queue = DispatchQueue(label: "arrive.media.ipc")
    private let key = DispatchSpecificKey<Void>()
    private var endpoint: Endpoint?
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var peers: [UUID: Peer] = [:]

    public init(paths: HubPaths, onFrame: @escaping Handler) {
        self.paths = paths
        self.onFrame = onFrame
        queue.setSpecific(key: key, value: ())
    }

    private func serialized(_ body: () throws -> Void) rethrows {
        if DispatchQueue.getSpecific(key: key) != nil { try body() }
        else { try queue.sync(execute: body) }
    }

    public func start() throws {
        try serialized {
            guard source == nil else { return }
            let fd = try LocalSocket.make()
            do { endpoint = try Endpoint(paths: paths, fd: fd, service: .media) }
            catch { Darwin.close(fd); throw error }
            let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            listener.setEventHandler { [weak self] in self?.acceptClients(fd) }
            listener.setCancelHandler { Darwin.close(fd) }
            source = listener
            listener.activate()
        }
    }

    public func stop() {
        serialized {
            source?.cancel()
            source = nil
            endpoint?.release()
            endpoint = nil
            for id in Array(peers.keys) { remove(id) }
        }
    }

    deinit { stop() }

    public func send(_ command: MediaCommand, to connection: UUID) {
        let clicked = ContinuousClock.now
        queue.async { [weak self] in
            guard let self, let peer = self.peers[connection], peer.credential != nil else { return }
            do {
                let frame = MediaFrame.command(command)
                let encoded = try MediaWire.encode(frame)
                guard peer.authorized(in: self.paths) else { throw HubError.notPaired }
                let now = ContinuousClock.now
                guard now < clicked + .milliseconds(500), try peer.stream.accept(frame, at: now) else { return }
                try LocalSocket.sendFrame(peer.fd, encoded, before: LocalSocket.now + 0.05)
            } catch { self.remove(connection) }
        }
    }

    private func acceptClients(_ fd: Int32) {
        guard source?.handle == UInt(fd) else { return }
        for _ in 0..<16 {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 { return }
            do {
                guard peers.count < 32 else { throw HubError.disconnected }
                try LocalSocket.configure(client)
                try LocalSocket.verifyPeer(client)
                let peer = Peer(client, queue: queue)
                let id = UUID()
                peers[id] = peer
                peer.source.setEventHandler { [weak self] in self?.receive(id) }
                peer.source.activate()
                maintain()
            } catch { Darwin.close(client) }
        }
    }

    // Check revocation even on a silent connection. No peers means no timer.
    private func maintain() {
        guard timer == nil else { return }
        let task = DispatchSource.makeTimerSource(queue: queue)
        task.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
        task.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ContinuousClock.now
            for (id, peer) in self.peers {
                if let start = peer.started, now >= start + .milliseconds(500) {
                    self.remove(id)
                } else if peer.credential == nil {
                    if now >= peer.connected + .seconds(2) { self.remove(id) }
                } else if peer.stream.expired(at: now) || !peer.authorized(in: self.paths) {
                    self.remove(id)
                }
            }
        }
        timer = task
        task.activate()
    }

    private func remove(_ id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.source.cancel()
        if peers.isEmpty {
            timer?.cancel()
            timer = nil
        }
        if peer.credential != nil { onFrame(id, nil, .now) }
    }

    private func receive(_ id: UUID) {
        guard let peer = peers[id] else { return }
        var bytes = [UInt8](repeating: 0, count: MediaHandshake.limit)
        let n = recv(peer.fd, &bytes, bytes.count, 0)
        if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard n > 0 else { remove(id); return }
        let now = ContinuousClock.now
        do {
            for byte in bytes.prefix(n) {
                if peer.started == nil { peer.started = now }
                if byte == 10 {
                    guard let first = peer.started, ContinuousClock.now < first + .milliseconds(500) else {
                        throw HubError.timeout
                    }
                    if peer.credential == nil {
                        peer.credential = try MediaHandshake.authenticate(peer.line, in: paths)
                        try LocalSocket.sendFrame(peer.fd, MediaHandshake.ready, before: LocalSocket.now + 0.05)
                    } else {
                        guard peer.authorized(in: paths) else { throw HubError.notPaired }
                        let frame = try MediaWire.decode(peer.line, direction: .toApp)
                        if try peer.stream.accept(frame, at: now) {
                            onFrame(id, frame, now)
                            guard peers[id] != nil else { return }
                        }
                    }
                    peer.line.removeAll(keepingCapacity: true)
                    peer.started = nil
                } else {
                    guard peer.line.count < MediaHandshake.limit else { throw HubError.invalidFrame }
                    peer.line.append(byte)
                }
            }
        } catch { remove(id) }
    }
}

private final class Peer {
    let fd: Int32
    let source: DispatchSourceRead
    let connected = ContinuousClock.now
    var credential: String?
    var started: ContinuousClock.Instant?
    var line = Data()
    var stream = MediaStream()

    init(_ fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { Darwin.close(fd) }
    }

    func authorized(in paths: HubPaths) -> Bool {
        guard let credential else { return false }
        return HubPaths.matches(credential, expected: try? paths.mediaToken())
    }
}
