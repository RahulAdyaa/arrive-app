import Foundation

public struct ActivityKey: Hashable, Sendable {
    public let source: String
    public let id: String

    public init(source: String, id: String) {
        self.source = source
        self.id = id
    }
}

public enum ActivityState: String, Codable, Sendable {
    case running, succeeded, failed, cancelled
}

public struct ActivityAction: Equatable, Codable, Sendable {
    public let kind: String

    public init?(kind: String) {
        guard ["revealInFinder", "focusApp"].contains(kind) else { return nil }
        self.kind = kind
    }
}

/// Optional Chrome metadata. Never infer transfer status from the display title.
public struct DownloadInfo: Equatable, Sendable {
    public static let source = "chrome.downloads"
    /// Read by the app itself. Nothing outside it can pair an "arrive." name.
    public static let localSource = "arrive.downloads"
    public static let revealLifetime: TimeInterval = 900

    public let isLarge: Bool
    public let paused: Bool
    public let interrupted: Bool
    public let endedAt: Date?
    /// The size Chrome expects. It tells this file from another download.
    public let total: Int64?
    /// What has arrived so far, also when nobody knows the whole size.
    public let received: Int64?

    public init(isLarge: Bool, paused: Bool = false, interrupted: Bool = false, endedAt: Date? = nil,
                total: Int64? = nil, received: Int64? = nil) {
        self.isLarge = isLarge
        self.paused = paused
        self.interrupted = interrupted
        self.endedAt = endedAt.map(Timestamp.normalized)
        self.total = total
        self.received = received
    }
}

/// Which run on GitHub a job follows. Arrive makes the address itself, so no
/// producer can have it open another page.
public struct ActionsRun: Equatable, Sendable {
    public static let source = "github.actions"
    public let repository: String
    public let id: Int64

    public init?(repository: String, id: Int64) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        func plain(_ part: Substring, _ extra: String) -> Bool {
            part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || extra.utf8.contains($0) }
        }
        guard parts.count == 2, (1...39).contains(parts[0].utf8.count), (1...100).contains(parts[1].utf8.count),
              parts[1] != ".", parts[1] != "..", plain(parts[0], "-"), plain(parts[1], "-_."), id > 0 else { return nil }
        self.repository = repository
        self.id = id
    }

    public var page: URL { URL(string: "https://github.com/\(repository)/actions/runs/\(id)")! }
}

/// A complete v1 snapshot. All required nullable keys must still be present on the wire.
public struct Activity: Codable, Equatable, Sendable {
    public let source: String
    public let id: String
    public let seq: Int
    public let title: String
    public let state: ActivityState
    public let progress: Double?
    public let eta: Date?
    public let startedAt: Date
    public let updatedAt: Date
    public let action: ActivityAction?
    public let download: DownloadInfo?
    public let run: ActionsRun?

    public var key: ActivityKey { ActivityKey(source: source, id: id) }
    public var isDownload: Bool { source == DownloadInfo.source || source == DownloadInfo.localSource }

    public init(
        source: String, id: String, seq: Int, title: String, state: ActivityState,
        progress: Double? = nil, eta: Date? = nil, startedAt: Date, updatedAt: Date,
        action: ActivityAction? = nil, download: DownloadInfo? = nil, run: ActionsRun? = nil
    ) {
        self.source = source
        self.id = id
        self.seq = seq
        self.title = title
        self.state = state
        self.progress = progress
        self.eta = eta.map(Timestamp.normalized)
        self.startedAt = Timestamp.normalized(startedAt)
        self.updatedAt = Timestamp.normalized(updatedAt)
        self.action = action
        self.download = source == DownloadInfo.source || source == DownloadInfo.localSource ? download : nil
        self.run = source == ActionsRun.source ? run : nil
    }

    func validate() throws {
        guard Wire.validSource(source),
              UUID(uuidString: id)?.uuidString.lowercased() == id,
              (1...9_007_199_254_740_991).contains(seq),
              title.unicodeScalars.count <= 128,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.rangeOfCharacter(from: .newlines) == nil,
              !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              progress.map({ (0...1).contains($0) }) ?? true,
              state == .running || eta == nil,
              Timestamp.valid(startedAt), Timestamp.valid(updatedAt),
              eta.map(Timestamp.valid) ?? true else { throw WireError.invalidActivity }
        if let total = download?.total, total <= 0 { throw WireError.invalidActivity }
        if let received = download?.received, received < 0 { throw WireError.invalidActivity }
        if let end = download?.endedAt {
            guard state != .running, Timestamp.valid(end), startedAt <= end, end <= updatedAt
            else { throw WireError.invalidActivity }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case v, type, source, id, seq, title, state, progress, eta, startedAt, updatedAt, action, download, run
    }

    private enum DownloadKeys: String, CodingKey {
        case isLarge, paused, interrupted, endedAt, total, received
    }

    private enum RunKeys: String, CodingKey { case repository, id }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .v) == 1,
              try values.decode(String.self, forKey: .type) == "activity"
        else { throw WireError.invalidActivity }

        // Preserve forward compatibility without accepting action payloads.
        let fields = try values.decode([String: String]?.self, forKey: .action)
        if let fields {
            guard fields.count == 1, let kind = fields["kind"], !kind.isEmpty
            else { throw WireError.invalidActivity }
            action = ActivityAction(kind: kind)
        } else {
            action = nil
        }
        source = try values.decode(String.self, forKey: .source)
        id = try values.decode(String.self, forKey: .id)
        seq = try values.decode(Int.self, forKey: .seq)
        title = try values.decode(String.self, forKey: .title)
        state = try values.decode(ActivityState.self, forKey: .state)
        progress = try values.decode(Double?.self, forKey: .progress)
        eta = try values.decode(String?.self, forKey: .eta).map(Timestamp.parse)
        startedAt = try Timestamp.parse(values.decode(String.self, forKey: .startedAt))
        updatedAt = try Timestamp.parse(values.decode(String.self, forKey: .updatedAt))
        if source == DownloadInfo.source, values.contains(.download) {
            let info = try values.nestedContainer(keyedBy: DownloadKeys.self, forKey: .download)
            download = try DownloadInfo(
                isLarge: info.decode(Bool.self, forKey: .isLarge),
                paused: info.decode(Bool.self, forKey: .paused),
                interrupted: info.decode(Bool.self, forKey: .interrupted),
                endedAt: info.decodeIfPresent(String.self, forKey: .endedAt).map(Timestamp.parse),
                total: info.decodeIfPresent(Int64.self, forKey: .total),
                received: info.decodeIfPresent(Int64.self, forKey: .received)
            )
        } else {
            download = nil
        }
        // Only an extra. A form Arrive doesn't know must not cost the job.
        if source == ActionsRun.source, let info = try? values.nestedContainer(keyedBy: RunKeys.self, forKey: .run),
           let repository = try? info.decode(String.self, forKey: .repository), let number = try? info.decode(Int64.self, forKey: .id) {
            run = ActionsRun(repository: repository, id: number)
        } else {
            run = nil
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(1, forKey: .v)
        try values.encode("activity", forKey: .type)
        try values.encode(source, forKey: .source)
        try values.encode(id, forKey: .id)
        try values.encode(seq, forKey: .seq)
        try values.encode(title, forKey: .title)
        try values.encode(state, forKey: .state)
        try values.encode(progress, forKey: .progress)
        try values.encode(eta.map(Timestamp.format), forKey: .eta)
        try values.encode(Timestamp.format(startedAt), forKey: .startedAt)
        try values.encode(Timestamp.format(updatedAt), forKey: .updatedAt)
        try values.encode(action, forKey: .action)
        if let download {
            var info = values.nestedContainer(keyedBy: DownloadKeys.self, forKey: .download)
            try info.encode(download.isLarge, forKey: .isLarge)
            try info.encode(download.paused, forKey: .paused)
            try info.encode(download.interrupted, forKey: .interrupted)
            try info.encodeIfPresent(download.endedAt.map(Timestamp.format), forKey: .endedAt)
            try info.encodeIfPresent(download.total, forKey: .total)
            try info.encodeIfPresent(download.received, forKey: .received)
        }
        if let run {
            var info = values.nestedContainer(keyedBy: RunKeys.self, forKey: .run)
            try info.encode(run.repository, forKey: .repository)
            try info.encode(run.id, forKey: .id)
        }
    }
}

/// Wire timestamps use UTC with either zero or exactly three fractional digits.
/// Split the milliseconds from the date to avoid formatter rounding differences.
private enum Timestamp {
    static func normalized(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded() / 1_000)
    }

    static func valid(_ date: Date) -> Bool {
        (-62_135_596_800.0..<253_402_300_800.0).contains(date.timeIntervalSince1970)
    }

    static func parse(_ value: String) throws -> Date {
        guard [20, 24].contains(value.utf8.count), value.hasSuffix("Z")
        else { throw WireError.invalidActivity }
        let whole = String(value.prefix(19)) + "Z"
        let style = Date.ISO8601FormatStyle()
        guard let date = try? style.parse(whole), style.format(date) == whole
        else { throw WireError.invalidActivity }
        if value.utf8.count == 20 { return date }
        let fraction = value.dropFirst(19).dropLast()
        guard fraction.first == ".", fraction.count == 4,
              fraction.dropFirst().utf8.allSatisfy({ (48...57).contains($0) }),
              let milliseconds = Int(fraction.dropFirst())
        else { throw WireError.invalidActivity }
        // Use the same epoch and rounding as the public initializer. Adding a
        // fraction to a Date can otherwise produce an adjacent floating point
        // value and a replay would appear to have changed its start time.
        return normalized(date.addingTimeInterval(Double(milliseconds) / 1_000))
    }

    static func format(_ date: Date) -> String {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        let millis = Int(((date.timeIntervalSince1970 - seconds) * 1_000).rounded())
        let whole = Date.ISO8601FormatStyle().format(Date(timeIntervalSince1970: seconds))
        if millis == 0 { return whole }
        return whole.dropLast() + String(format: ".%03dZ", millis)
    }
}
