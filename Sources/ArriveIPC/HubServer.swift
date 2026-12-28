import Darwin
import Foundation
import HubCore

/// One ordered stream of accepted activities, delivered off the main queue.
public final class HubServer {
    private let paths: HubPaths
    private let onActivity: (Activity) throws -> Bool
    private let onReveal: ((ActivityKey, Int, Bool) -> Void)?
    private let onOrigin: ((ActivityKey, JobOrigin) -> Void)?
    private let lock = NSLock()
    private var listener: Listener?

    /// Both callbacks run in order on the listener queue. The reveal callback
    /// reports availability separately because disconnects never mutate a job.
    /// The origin comes once for each job of a connection, before its activity.
    public init(paths: HubPaths, onReveal: ((ActivityKey, Int, Bool) -> Void)? = nil,
                onOrigin: ((ActivityKey, JobOrigin) -> Void)? = nil,
                onActivity: @escaping (Activity) throws -> Bool) {
        self.paths = paths
        self.onReveal = onReveal
        self.onOrigin = onOrigin
        self.onActivity = onActivity
    }

    public func start() throws {
        try start(wallClock: Date.init)
    }

    func start(wallClock: @escaping () -> Date) throws {
        try lock.withLock {
            guard listener == nil else { return }
            let newListener = try Listener(paths: paths, wallClock: wallClock,
                                           onReveal: onReveal, onOrigin: onOrigin, onActivity: onActivity)
            listener = newListener
            newListener.start()
        }
    }

    /// Forward a deliberate click to its original live channel once.
    public func reveal(_ key: ActivityKey, seq: Int) {
        lock.withLock { listener?.reveal(key, seq: seq) }
    }

    public func stop() {
        lock.withLock {
            listener?.stop()
            listener = nil
        }
    }

    deinit { stop() }
}

/// Keep an exclusive, close-on-exec lease on this profile. After a crash, the
/// next process can reclaim only a socket matching our persisted file identity.
final class Endpoint {
    enum Service { case activities, media, agents }

    let paths: HubPaths
    private let path: String
    private let lease: FileHandle
    private let identity: String

    init(paths: HubPaths, fd: Int32, service: Service = .activities) throws {
        self.paths = paths
        let lockName: String
        switch service {
        case .activities: path = paths.socketPath; lockName = "hub.lock"
        case .media: path = paths.mediaSocketPath; lockName = "med.lock"
        case .agents: path = paths.agentSocketPath; lockName = "agt.lock"
        }
        let lockPath = paths.directory.appendingPathComponent(lockName).path
        guard let lease = try paths.privateFile(lockPath, create: true),
              flock(lease.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw HubError.addressInUse }
        self.lease = lease
        try Self.reclaim(paths: paths, path: path, lease: lease)

        if service == .activities { try paths.bootstrapCLI() }
        if service == .agents { try paths.rotateAgentKey() }
        // Do not expose the endpoint until we have recorded its identity.
        // Keep the basename as short as hub.sock for sockaddr_un.
        let name = String(UUID().uuidString.prefix(8))
        let staging = paths.directory.appendingPathComponent(name).path
        guard try LocalSocket.at(staging, perform: { Darwin.bind(fd, $0, $1) }) == 0 else {
            throw HubError.system(errno)
        }
        guard lchmod(staging, 0o600) == 0, let identity = try paths.socketIdentity(at: staging) else {
            throw HubError.unsafeFile
        }
        self.identity = identity
        var published = false
        defer {
            if !published, (try? paths.socketIdentity(at: staging)) == identity { _ = unlink(staging) }
        }
        try lease.truncate(atOffset: 0)
        try lease.seek(toOffset: 0)
        try lease.write(contentsOf: Data("\(identity)\n\(name)".utf8))
        guard Darwin.listen(fd, 64) == 0 else { throw HubError.system(errno) }
        guard renamex_np(staging, path, UInt32(RENAME_EXCL)) == 0 else {
            throw HubError.system(errno)
        }
        published = true
    }

    /// A volume's device number can change at reboot. Only the holder of
    /// the exclusive lease may compare persisted identities this way. The
    /// inode and both birth-time fields must still match byte for byte.
    private static func matchesLease(_ record: String, socket: String) -> Bool {
        func stableFields(_ value: String) -> Substring? {
            // dev_t is signed. Accept only the canonical decimal form we write.
            let digits = value.dropFirst(value.hasPrefix("-") ? 1 : 0)
            guard let dash = digits.firstIndex(of: "-"),
                  let device = dev_t(value[..<dash]), String(device) == value[..<dash] else { return nil }
            return value[dash...]
        }
        guard let saved = stableFields(record), let current = stableFields(socket) else { return false }
        return saved == current
    }

    /// A single record covers either side of the publication rename. Older
    /// versions stored just the identity, which can only authorize hub.sock.
    private static func reclaim(paths: HubPaths, path: String, lease: FileHandle) throws {
        let data = try lease.read(upToCount: 128) ?? Data()
        let parts = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        let validName = parts.count == 2 && parts[1].utf8.count == 8 &&
            parts[1].utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
        if let stale = try paths.socketIdentity(at: path) {
            guard (path == paths.socketPath && parts.count == 1) || validName,
                  matchesLease(parts[0], socket: stale),
                  unlink(path) == 0 else { throw HubError.addressInUse }
        } else if validName {
            // Never guess a name or remove an unrecorded or replaced entry.
            let staging = paths.directory.appendingPathComponent(parts[1]).path
            if let stale = try? paths.socketIdentity(at: staging), matchesLease(parts[0], socket: stale) {
                _ = unlink(staging)
            }
        }
    }

    func release() {
        if (try? paths.socketIdentity(at: path)) == identity { _ = unlink(path) }
        // A concurrently spawning child may still hold a duplicate until
        // exec. Release ownership now so a fast restart can take the lock.
        _ = flock(lease.fileDescriptor, LOCK_UN)
        try? lease.close()
    }
}

private final class Listener {
    private let queue = DispatchQueue(label: "arrive.ipc")
    private let endpoint: Endpoint
    private let source: DispatchSourceRead
    private let onActivity: (Activity) throws -> Bool
    private let onReveal: ((ActivityKey, Int, Bool) -> Void)?
    private let onOrigin: ((ActivityKey, JobOrigin) -> Void)?
    private var sessions: [Int32: Session] = [:]
    private var timer: DispatchSourceTimer?

    // Reveal expires across sleep, independently of socket uptime and heartbeats.
    private let wallClock: () -> Date
    private var routes: [ActivityKey: (fd: Int32, seq: Int, expiresAt: Date)] = [:]

    init(paths: HubPaths, wallClock: @escaping () -> Date, onReveal: ((ActivityKey, Int, Bool) -> Void)?,
         onOrigin: ((ActivityKey, JobOrigin) -> Void)?, onActivity: @escaping (Activity) throws -> Bool) throws {
        self.wallClock = wallClock
        self.onReveal = onReveal
        self.onOrigin = onOrigin
        let fd = try LocalSocket.make()
        do {
            endpoint = try Endpoint(paths: paths, fd: fd)
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.onActivity = onActivity
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { Darwin.close(fd) }
    }

    func start() {
        source.setEventHandler { [weak self] in self?.acceptClients() }
        source.activate()
    }

    func stop() {
        source.cancel()
        endpoint.release()
        // A callback may be delivering to the main queue. Never wait for it here.
        queue.async {
            self.timer?.cancel()
            for fd in Array(self.sessions.keys) { self.remove(fd) }
        }
    }

    private func acceptClients() {
        for _ in 0..<32 where !source.isCancelled {
            let fd = Darwin.accept(Int32(source.handle), nil, nil)
            if fd < 0 { return }
            do {
                guard sessions.count < 128 else { throw HubError.disconnected }
                try LocalSocket.configure(fd)
                try LocalSocket.verifyPeer(fd)
                let session = Session(fd: fd, queue: queue)
                sessions[fd] = session
                session.readSource.setEventHandler { [weak self] in self?.receive(fd) }
                session.readSource.activate()
                watchCredentials()
            } catch {
                Darwin.close(fd)
            }
        }
    }

    /// Only run maintenance while clients are connected. An idle, revoked
    /// session is closed within one tick even if it never sends another frame.
    private func watchCredentials() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = self.wallClock()
            for (key, route) in self.routes where route.expiresAt <= now {
                self.forget(key)
            }
            for (fd, session) in self.sessions {
                if let binding = session.binding {
                    if !binding.isCurrent(in: self.endpoint.paths) || session.expired(at: LocalSocket.now) {
                        self.remove(fd)
                    }
                } else if LocalSocket.now - session.connectedAt > 5 {
                    self.remove(fd)
                }
            }
        }
        timer.activate()
    }

    func reveal(_ key: ActivityKey, seq: Int) {
        queue.async { [weak self] in
            guard let self, !self.source.isCancelled,
                  let route = self.routes[key], route.seq == seq,
                  let session = self.sessions[route.fd] else { return }
            guard session.binding?.isCurrent(in: self.endpoint.paths) == true else {
                self.remove(route.fd)
                return
            }
            // A click can land between maintenance ticks, including on wake.
            guard self.wallClock() < route.expiresAt else {
                self.forget(key)
                return
            }
            let frame: [String: Any] = ["v": 1, "type": "invoke", "id": key.id,
                                        "seq": seq, "kind": "revealInFinder"]
            do {
                let data = try JSONSerialization.data(withJSONObject: frame)
                try LocalSocket.sendFrame(route.fd, data, before: LocalSocket.now + 0.05)
            } catch {
                self.remove(route.fd)
            }
        }
    }

    private func forget(_ key: ActivityKey) {
        guard let route = routes.removeValue(forKey: key) else { return }
        sessions[route.fd]?.revealKeys.removeAll { $0 == key }
        onReveal?(key, route.seq, false)
    }

    private func updateRoute(_ activity: Activity, session: Session) {
        guard activity.source == DownloadInfo.source else { return }
        forget(activity.key)
        let now = wallClock()
        guard let offer = RevealOffer(activity, now: now), now < offer.expiresAt else { return }
        if session.revealKeys.count == RevealOffer.limit {
            // An offline completion may expire out of arrival order between timer ticks.
            for key in session.revealKeys where routes[key].map({ $0.expiresAt <= now }) == true {
                forget(key)
            }
        }
        if session.revealKeys.count == RevealOffer.limit, let oldest = session.revealKeys.first {
            forget(oldest)
        }
        session.revealKeys.append(activity.key)
        routes[activity.key] = (Int32(session.readSource.handle), offer.seq, offer.expiresAt)
        onReveal?(activity.key, offer.seq, true)
    }

    private func remove(_ fd: Int32) {
        guard let session = sessions.removeValue(forKey: fd) else { return }
        session.readSource.cancel()
        for key in session.revealKeys { forget(key) }
        if sessions.isEmpty {
            timer?.cancel()
            timer = nil
        }
    }

    private func receive(_ fd: Int32) {
        guard !source.isCancelled, let session = sessions[fd] else { return }
        // One bounded read per callback lets other clients run between bursts.
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let n = recv(fd, &buffer, buffer.count, 0)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0 else { remove(fd); return }
        do {
            for byte in buffer.prefix(n) {
                if byte == 10 {
                    guard !source.isCancelled else { return }
                    let response = try response(to: session.frame, from: session)
                    let encoded = try JSONSerialization.data(withJSONObject: response)
                    try LocalSocket.sendFrame(fd, encoded, before: LocalSocket.now + 0.05)
                    session.lastFrameAt = LocalSocket.now
                    session.frame.removeAll(keepingCapacity: true)
                } else {
                    guard session.frame.count < Wire.maxFrameBytes else { throw HubError.invalidFrame }
                    session.frame.append(byte)
                }
            }
        } catch {
            remove(fd)
        }
    }

    private func response(to frame: Data, from session: Session) throws -> [String: Any] {
        guard let binding = session.binding else {
            let hello = try Wire.checkFrame(frame)
            guard hello["type"] as? String == "hello",
                  let name = hello["source"] as? String, Wire.validSource(name), !name.hasPrefix("arrive."),
                  let secret = hello["token"] as? String, secret.utf8.count == 64
            else { throw HubError.invalidFrame }
            let binding = Binding(source: name, token: secret)
            guard binding.isCurrent(in: endpoint.paths) else { throw HubError.notPaired }
            session.binding = binding
            return ["v": 1, "type": "ready", "source": name]
        }
        guard binding.isCurrent(in: endpoint.paths) else { throw HubError.notPaired }
        do {
            let activity = try Wire.decodeActivity(frame, source: binding.source)
            if let onOrigin, let origin = session.origin, session.introduce(activity.key) { onOrigin(activity.key, origin) }
            let applied = try onActivity(activity)
            // Duplicate terminal frames must never transfer ownership of a
            // click to a different connection, even with the same credential.
            if applied { updateRoute(activity, session: session) }
            return ["v": 1, "type": "ack", "id": activity.id, "seq": activity.seq,
                    "result": applied ? "applied" : "ignored"]
        } catch WireError.invalidFrame {
            throw HubError.invalidFrame
        } catch {
            return ["v": 1, "type": "error", "code": "invalid_activity"]
        }
    }
}

final class Session {
    let readSource: DispatchSourceRead
    let connectedAt = LocalSocket.now
    var frame = Data()
    fileprivate var binding: Binding?
    var lastFrameAt = LocalSocket.now
    /// Looked up with the first job. The process may be gone at a click.
    private(set) lazy var origin = LocalSocket.peerPID(Int32(readSource.handle)).flatMap { JobOrigin.of($0) }
    private var introduced: Set<ActivityKey> = []

    func introduce(_ key: ActivityKey) -> Bool {
        if introduced.count >= 256 { introduced.removeAll() }
        return introduced.insert(key).inserted
    }

    // Completed jobs have no heartbeat. Only unexpired actions keep
    // their reverse channel alive in the absence of new snapshots.
    var revealKeys: [ActivityKey] = []
    func expired(at now: TimeInterval) -> Bool { revealKeys.isEmpty && now - lastFrameAt >= 60 }

    init(fd: Int32, queue: DispatchQueue) {
        readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setCancelHandler { Darwin.close(fd) }
    }
}

private struct Binding {
    let source: String
    let token: String

    func isCurrent(in paths: HubPaths) -> Bool {
        HubPaths.matches(token, expected: try? paths.token(source))
    }
}
