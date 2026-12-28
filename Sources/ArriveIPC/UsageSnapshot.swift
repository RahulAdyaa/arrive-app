import Foundation

public struct UsageWindow: Codable, Equatable, Sendable {
    public let usedPercent: Double
    public let resetsAt: Date

    public init?(usedPercent: Double, resetsAt: Date) {
        // Keep non-finite values and millisecond timestamps mistaken for
        // epoch seconds out of both the UI and the wire format.
        guard (0...100).contains(usedPercent),
              (0..<253_402_300_800).contains(resetsAt.timeIntervalSince1970) else { return nil }
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let window = try UsageWindow(usedPercent: values.decode(Double.self, forKey: .usedPercent),
                                           resetsAt: values.decode(Date.self, forKey: .resetsAt))
        else { throw HubError.invalidFrame }
        self = window
    }
}

public struct UsageSnapshot: Codable, Equatable, Sendable {
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?

    public init?(fiveHour: UsageWindow?, weekly: UsageWindow?) {
        guard fiveHour != nil || weekly != nil else { return nil }
        self.fiveHour = fiveHour
        self.weekly = weekly
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let snapshot = try UsageSnapshot(
            fiveHour: values.decodeIfPresent(UsageWindow.self, forKey: .fiveHour),
            weekly: values.decodeIfPresent(UsageWindow.self, forKey: .weekly)
        ) else { throw HubError.invalidFrame }
        self = snapshot
    }

    public func current(at now: Date) -> UsageSnapshot? {
        func live(_ window: UsageWindow?, length: TimeInterval) -> UsageWindow? {
            guard let window, window.resetsAt > now,
                  window.resetsAt.timeIntervalSince(now) <= length + 60 else { return nil }
            return window
        }
        return UsageSnapshot(fiveHour: live(fiveHour, length: 5 * 3600),
                             weekly: live(weekly, length: 7 * 86400))
    }
}

/// Extract just the documented rate-limit fields. Project paths, session IDs,
/// spend and the rest of the status line never enter an IPC message.
public enum ClaudeUsage {
    private struct Window: Decodable {
        let used_percentage: Double
        let resets_at: Int64

        var value: UsageWindow? {
            UsageWindow(usedPercent: used_percentage, resetsAt: Date(timeIntervalSince1970: Double(resets_at)))
        }
    }

    private struct StatusLine: Decodable {
        enum Key: String, CodingKey { case rate_limits, five_hour, seven_day }
        let usage: UsageSnapshot?

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            let limits = try root.nestedContainer(keyedBy: Key.self, forKey: .rate_limits)
            let short = try? limits.decode(Window.self, forKey: .five_hour)
            let long = try? limits.decode(Window.self, forKey: .seven_day)
            usage = UsageSnapshot(fiveHour: short?.value, weekly: long?.value)
        }
    }

    static func extract(_ data: Data, now: Date = .now) -> UsageSnapshot? {
        guard data.count <= 1_048_576,
              let line = try? JSONDecoder().decode(StatusLine.self, from: data) else { return nil }
        return line.usage?.current(at: now)
    }

    public static func submit(_ data: Data) {
        guard let paths = try? HubPaths(createDirectory: false) else { return }
        submit(data, paths: paths)
    }

    static func submit(_ data: Data, paths: HubPaths) {
        let deadline = LocalSocket.now + 0.12
        guard let usage = extract(data) else { return }
        try? AgentWire.send(AgentWire.encode(usage, token: paths.agentToken()), paths: paths, before: deadline)
    }
}
