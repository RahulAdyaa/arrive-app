import Foundation
import HubCore

public enum MediaState: String, Sendable { case playing, paused }
public enum MediaAction: String, Sendable { case play, pause }
public enum MediaStatus: String, Sendable { case ok, stale, unsupported, failed }

public struct MediaSnapshot: Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let site: MediaSite
    public let state: MediaState
    public let ageMs: Int
    public let title: String?
    public let artist: String?
    public let controls: [MediaAction]

    public init(id: String, seq: Int, site: MediaSite, state: MediaState, ageMs: Int,
                title: String? = nil, artist: String? = nil, controls: [MediaAction]) {
        self.id = id
        self.seq = seq
        self.site = site
        self.state = state
        self.ageMs = ageMs
        self.title = title
        self.artist = artist
        self.controls = controls
    }
}

public struct MediaCommand: Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let request: Int
    public let action: MediaAction

    public init(id: String, seq: Int, request: Int, action: MediaAction) {
        self.id = id
        self.seq = seq
        self.request = request
        self.action = action
    }
}

public struct MediaCommandResult: Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let request: Int
    public let status: MediaStatus

    public init(id: String, seq: Int, request: Int, status: MediaStatus) {
        self.id = id
        self.seq = seq
        self.request = request
        self.status = status
    }
}

public enum MediaFrame: Equatable, Sendable {
    case snapshot(MediaSnapshot)
    case clear(id: String, seq: Int)
    case command(MediaCommand)
    case result(MediaCommandResult)

    public var seq: Int {
        switch self {
        case .snapshot(let frame): return frame.seq
        case .clear(_, let seq): return seq
        case .command(let frame): return frame.seq
        case .result(let frame): return frame.seq
        }
    }

    public var id: String {
        switch self {
        case .snapshot(let frame): return frame.id
        case .clear(let id, _): return id
        case .command(let frame): return frame.id
        case .result(let frame): return frame.id
        }
    }
}

/// Only typed, reconstituted payloads cross either boundary. The native host
/// handles the private socket handshake separately from worker messages.
public enum MediaWire {
    public enum Direction { case toApp, toWorker }
    public static let maxFrameBytes = 4096
    public static let maxCounter = 2_147_483_647

    // An unusable label costs one field, never the whole player or connection.
    package static func label(_ raw: String?) -> String? {
        guard let value = raw?.precomposedStringWithCanonicalMapping,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= 512, value.unicodeScalars.count <= 160,
              !value.contains("://"),
              !value.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("www."),
              !value.unicodeScalars.contains(where: {
                  switch $0.value {
                  case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069: return true
                  default: return false
                  }
              }) else { return nil }
        return value
    }

    public static func decode(_ data: Data, direction: Direction) throws -> MediaFrame {
        let invalid = WireError.invalidFrame
        guard data.count <= maxFrameBytes else { throw invalid }
        let fields = try Wire.checkFrame(data)
        func integer(_ key: String, in valid: ClosedRange<Int> = 1...maxCounter) throws -> Int {
            guard let number = fields[key] as? NSNumber,
                  ["i", "q", "s", "l", "I", "Q", "S", "L"].contains(String(cString: number.objCType)),
                  let value = Int(exactly: number), valid.contains(value) else { throw invalid }
            return value
        }
        let common: Set<String> = ["v", "source", "type", "id", "seq"]
        guard fields["source"] as? String == "chrome.media",
              let id = fields["id"] as? String, id.utf8.count == 32,
              id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let type = fields["type"] as? String else { throw invalid }
        let seq = try integer("seq")
        let keys = Set(fields.keys)
        switch (direction, type) {
        case (.toApp, "snapshot"):
            let required = common.union(["site", "state", "ageMs", "controls"])
            guard required.isSubset(of: keys), keys.isSubset(of: required.union(["title", "artist"])),
                  let site = MediaSite(rawValue: fields["site"] as? String ?? ""),
                  let state = MediaState(rawValue: fields["state"] as? String ?? ""),
                  let values = fields["controls"] as? [String],
                  values.isEmpty || values == [state == .playing ? "pause" : "play"],
                  fields["title"] == nil || fields["title"] is String,
                  fields["artist"] == nil || fields["artist"] is String else { throw invalid }
            return .snapshot(MediaSnapshot(id: id, seq: seq, site: site, state: state,
                ageMs: try integer("ageMs", in: 0...86_400_000),
                title: label(fields["title"] as? String), artist: label(fields["artist"] as? String),
                controls: values.compactMap(MediaAction.init(rawValue:))))
        case (.toApp, "clear"):
            guard keys == common else { throw invalid }
            return .clear(id: id, seq: seq)
        case (.toWorker, "command"):
            guard keys == common.union(["request", "action"]),
                  let action = MediaAction(rawValue: fields["action"] as? String ?? "") else { throw invalid }
            return .command(MediaCommand(id: id, seq: seq, request: try integer("request"), action: action))
        case (.toApp, "result"):
            guard keys == common.union(["request", "status"]),
                  let status = MediaStatus(rawValue: fields["status"] as? String ?? "") else { throw invalid }
            return .result(MediaCommandResult(id: id, seq: seq, request: try integer("request"), status: status))
        default: throw invalid
        }
    }

    public static func encode(_ frame: MediaFrame) throws -> Data {
        var fields: [String: Any] = ["v": 1, "source": "chrome.media", "id": frame.id, "seq": frame.seq]
        var direction = Direction.toApp
        switch frame {
        case .clear:
            fields["type"] = "clear"
        case .snapshot(let snap):
            fields["type"] = "snapshot"
            fields["site"] = snap.site.rawValue
            fields["state"] = snap.state.rawValue
            fields["ageMs"] = snap.ageMs
            fields["controls"] = snap.controls.map(\.rawValue)
            fields["title"] = label(snap.title)
            fields["artist"] = label(snap.artist)
        case .command(let command):
            direction = .toWorker
            fields["type"] = "command"
            fields["request"] = command.request
            fields["action"] = command.action.rawValue
        case .result(let result):
            fields["type"] = "result"
            fields["request"] = result.request
            fields["status"] = result.status.rawValue
        }
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
        _ = try decode(data, direction: direction)
        return data
    }
}
