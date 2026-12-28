import Darwin
import Foundation
import HubCore

/// Only a confirmed Chrome completion may advertise a producer-side action.
struct RevealOffer: Equatable {
    static let limit = 128
    let id: String
    let seq: Int
    let expiresAt: Date

    init?(_ activity: Activity, now: Date = .now) {
        guard activity.source == DownloadInfo.source, activity.state == .succeeded,
              activity.action?.kind == "revealInFinder" else { return nil }
        id = activity.id
        seq = activity.seq
        // Give legacy and future-dated completions at most one lifetime from receipt.
        let end = min(activity.download?.endedAt ?? now, now)
        expiresAt = end.addingTimeInterval(DownloadInfo.revealLifetime)
    }
}

/// One authenticated connection per reporter. Invoke on a background queue.
/// After an error, the next send reconnects and authenticates from scratch.
public final class HubClient {
    private let paths: HubPaths
    private let source: String
    private let lock = NSLock()
    private var socket: Int32?

    private let onInvoke: ((String, Int) -> Void)?
    private var offers: [RevealOffer] = []

    /// onInvoke runs synchronously inside send or readInvocation. Its handler
    /// must not reenter this client. One-way reporters leave it nil.
    public init(paths: HubPaths, source: String, onInvoke: ((String, Int) -> Void)? = nil) {
        self.onInvoke = onInvoke
        self.paths = paths
        self.source = source
    }

    deinit { close() }

    public func close() {
        lock.withLock { disconnect() }
    }

    private func disconnect() {
        if let socket { Darwin.close(socket) }
        socket = nil
        offers.removeAll()
    }

    /// Borrowed only for poll() on the native host's serial I/O thread.
    public var connectedFileDescriptor: Int32? { lock.withLock { socket } }

    /// Read a single unsolicited message while no activity is in flight.
    public func readInvocation() throws {
        try lock.withLock {
            guard let socket else { throw HubError.disconnected }
            do {
                let frame = try LocalSocket.readReply(socket, before: LocalSocket.now + 0.6)
                try handleInvocation(frame)
            } catch {
                disconnect()
                throw error
            }
        }
    }

    private func handleInvocation(_ frame: [String: Any]) throws {
        guard let onInvoke, frame["type"] as? String == "invoke" else { throw HubError.invalidFrame }
        // Ignore stale, unsupported or malformed requests. No untrusted
        // filenames or additional parameters can reach the handler.
        guard frame["kind"] as? String == "revealInFinder",
              let id = frame["id"] as? String,
              let number = frame["seq"] as? NSNumber,
              ["q", "i", "s", "l", "Q", "I", "S", "L"].contains(String(cString: number.objCType)),
              let seq = Int(exactly: number),
              offers.contains(where: { $0.id == id && $0.seq == seq && $0.expiresAt > .now }) else { return }
        onInvoke(id, seq)
    }

    /// Returns false if the receiver already processed this snapshot.
    @discardableResult
    public func send(_ activity: Activity) throws -> Bool {
        try lock.withLock {
            let offer = RevealOffer(activity)
            guard activity.source == source, offer == nil || onInvoke != nil else { throw HubError.invalidActivity }
            let deadline = LocalSocket.now + 0.6
            do {
                let fd = try connection(before: deadline)
                try LocalSocket.sendFrame(fd, JSONEncoder().encode(activity), before: deadline)
                var reply = try LocalSocket.readReply(fd, before: deadline)
                while reply["type"] as? String == "invoke" {
                    try handleInvocation(reply)
                    reply = try LocalSocket.readReply(fd, before: deadline)
                }
                if reply["type"] as? String == "error", reply["code"] as? String == "invalid_activity" {
                    throw HubError.invalidActivity
                }
                guard reply["type"] as? String == "ack",
                      reply["id"] as? String == activity.id, reply["seq"] as? Int == activity.seq,
                      let result = reply["result"] as? String, ["applied", "ignored"].contains(result)
                else { throw HubError.invalidFrame }
                guard result == "applied" else { return false }
                if let offer, offer.expiresAt > .now {
                    offers.removeAll { $0.expiresAt <= .now }
                    if offers.count == RevealOffer.limit { offers.removeFirst() }
                    offers.append(offer)
                }
                return true
            } catch {
                disconnect()
                throw error
            }
        }
    }

    private func connection(before deadline: TimeInterval) throws -> Int32 {
        if let socket { return socket }
        // Only load the credential after the socket is connected and the UID verified.
        let fd = try LocalSocket.connect(to: paths, before: deadline)
        socket = fd
        let hello: [String: Any] = ["v": 1, "type": "hello", "source": source, "token": try paths.token(source)]
        try LocalSocket.sendFrame(fd, JSONSerialization.data(withJSONObject: hello), before: deadline)
        let response = try LocalSocket.readReply(fd, before: deadline)
        guard response["type"] as? String == "ready", response["source"] as? String == source else {
            throw HubError.invalidFrame
        }
        return fd
    }
}
