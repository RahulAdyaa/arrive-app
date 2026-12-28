import ArriveIPC
import Foundation

struct BrowserTrack: Equatable, Sendable {
    let connection: UUID
    let id: String
    let seq: Int
    let site: MediaSite
    let title: String?
    let artist: String?
    let isPlaying: Bool
    let canControl: Bool
    let since: ContinuousClock.Instant
}

/// Keep one selection per browser worker, entirely separate from activities.
/// All times use the continuous clock so sleep cannot renew a paused song.
struct BrowserSelection {
    typealias Instant = ContinuousClock.Instant
    private struct Peer {
        var seq = 0
        var request = 0
        var track: BrowserTrack?
        var deadline: Instant?
        var expiredPause: String?
        var pending: (command: MediaCommand, until: Instant)?

        mutating func clear() {
            track = nil
            deadline = nil
            pending = nil
        }
    }

    private var peers: [UUID: Peer] = [:]
    private(set) var current: BrowserTrack?
    var deadline: Instant? { peers.values.compactMap(\.deadline).min() }

    mutating func expire(at now: Instant) {
        for (key, peer) in peers {
            if let end = peer.deadline, end <= now {
                if let track = peer.track, !track.isPlaying { peers[key]?.expiredPause = track.id }
                peers[key]?.clear()
            }
        }
        // Start from the incumbent so an exact tie cannot switch the card.
        var best = current.flatMap { peers[$0.connection]?.track }
        for candidate in peers.values.compactMap(\.track) {
            if let old = best {
                if candidate.isPlaying != old.isPlaying {
                    if !candidate.isPlaying { continue }
                } else if candidate.since <= old.since { continue }
            }
            best = candidate
        }
        current = best
    }

    mutating func receive(_ frame: MediaFrame?, from connection: UUID, at received: Instant) {
        expire(at: received)
        defer { expire(at: received) }
        guard let frame else { peers[connection] = nil; return }
        var peer = peers[connection] ?? Peer()
        switch frame {
        case .command: return
        case .result(let result):
            guard let pending = peer.pending, pending.until > received,
                  result.id == pending.command.id, result.seq == pending.command.seq,
                  result.request == pending.command.request else { return }
            // Acknowledgements never change the displayed playback state.
            peer.pending = nil
        case .clear(let id, let seq):
            guard seq > peer.seq else { return }
            peer.seq = seq
            if peer.track?.id == id { peer.clear() }
        case .snapshot(let update):
            guard update.seq > peer.seq else { return }
            peer.seq = update.seq
            let playing = update.state == .playing
            if peer.track?.id != update.id { peer.clear() }
            if !playing && update.id == peer.expiredPause {
                peers[connection] = peer
                return
            }
            var since = received - .milliseconds(update.ageMs)
            if let old = peer.track, old.isPlaying == playing {
                // Neither repeated metadata nor a lower reported age may
                // extend a pause or move a player ahead of a newer winner.
                since = playing ? old.since : min(since, old.since)
            }
            guard playing ? update.ageMs >= 1000 : received < since + .seconds(300) else {
                if !playing { peer.expiredPause = update.id }
                peer.clear()
                peers[connection] = peer
                return
            }
            peer.expiredPause = nil
            peer.deadline = playing ? received + .seconds(4) : min(received + .seconds(4), since + .seconds(300))
            peer.track = BrowserTrack(connection: connection, id: update.id, seq: update.seq,
                site: update.site, title: update.title, artist: update.artist, isPlaying: playing,
                canControl: update.controls.contains(playing ? .pause : .play), since: since)
        }
        peers[connection] = peer
    }

    mutating func command(for clicked: BrowserTrack, at now: Instant) -> MediaCommand? {
        expire(at: now)
        guard current == clicked, clicked.canControl, var peer = peers[clicked.connection],
              peer.request < MediaWire.maxCounter, peer.pending.map({ $0.until <= now }) ?? true else { return nil }
        peer.request += 1
        let command = MediaCommand(id: clicked.id, seq: clicked.seq, request: peer.request,
                                   action: clicked.isPlaying ? .pause : .play)
        peer.pending = (command, now + .seconds(2))
        peers[clicked.connection] = peer
        return command
    }
}

@MainActor
final class BrowserMedia {
    var onChange: ((BrowserTrack?) -> Void)?
    private var server: MediaServer?
    private var selection = BrowserSelection()
    private var generation = UUID()
    private var expiry: Task<Void, Never>?
    private(set) var current: BrowserTrack?

    func start(paths: HubPaths) {
        guard server == nil else { return }
        let session = UUID()
        generation = session
        let receiver = MediaServer(paths: paths) { [weak self] connection, frame, at in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == session else { return }
                self.selection.receive(frame, from: connection, at: at)
                self.refresh()
            }
        }
        do {
            try receiver.start()
            server = receiver
        } catch {
            receiver.stop() // Native music and downloads remain independent.
        }
    }

    func stop() {
        generation = UUID()
        server?.stop()
        server = nil
        selection = BrowserSelection()
        refresh()
    }

    func perform(_ track: BrowserTrack) {
        guard let command = selection.command(for: track, at: .now) else { refresh(); return }
        server?.send(command, to: track.connection)
    }

    private func refresh() {
        selection.expire(at: .now)
        expiry?.cancel()
        expiry = nil
        if let deadline = selection.deadline {
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                self?.refresh()
            }
        }
        if current != selection.current {
            current = selection.current
            onChange?(current)
        }
    }

    deinit { expiry?.cancel() }
}
