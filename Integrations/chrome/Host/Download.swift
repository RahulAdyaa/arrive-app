import Foundation
import HubCore

/// This is a private extension message. Build the v1 snapshot from a narrow
/// set of values so paths, URLs and browser IDs cannot enter Arrive.
enum Download {
    static let source = DownloadInfo.source
    private static let fields: Set<String> = [
        "v", "type", "id", "seq", "startedAt", "updatedAt", "state",
        "bytesReceived", "totalBytes", "eta", "paused", "canResume", "cancelled", "exists"
    ]
    private static let optionalFields: Set<String> = ["fileName", "endedAt"]

    /// The extension extracts and shortens the basename. Never salvage a
    /// component from a malformed message that may contain a path or URL.
    private static func safeName(_ value: Any?) -> String? {
        guard let raw = value as? String, raw.unicodeScalars.count <= 128,
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil,
              raw.rangeOfCharacter(from: .newlines) == nil,
              !raw.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || $0.properties.generalCategory == .control
              }) else { return nil }
        let name = raw.trimmingCharacters(in: .whitespaces)
        guard name.count <= 60, !name.allSatisfy({ $0 == "." }) else { return nil }
        return name
    }

    static func activity(_ data: Data, now: Date = .now) throws -> Activity {
        let object = try Wire.checkFrame(data)
        guard Set(object.keys).subtracting(optionalFields) == fields, object["type"] as? String == "download",
              let id = object["id"] as? String, UUID(uuidString: id)?.uuidString.lowercased() == id,
              let state = object["state"] as? String else { throw WireError.invalidFrame }

        // Foundation can bridge true as 1 and 0 as false. Enforce the native
        // message's JSON types before any numbers reach the socket.
        func integer(_ key: String, minimum: Int = 0) throws -> Int {
            guard let value = object[key] as? NSNumber,
                  ["i", "q", "s", "l", "I", "Q", "S", "L"].contains(String(cString: value.objCType)),
                  let number = Int(exactly: value), (minimum...9_007_199_254_740_991).contains(number)
            else { throw WireError.invalidFrame }
            return number
        }

        func flag(_ key: String) throws -> Bool {
            guard let value = object[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID()
            else { throw WireError.invalidFrame }
            return value.boolValue
        }

        func date(_ key: String) throws -> Date {
            let milliseconds = try integer(key)
            guard milliseconds < 253_402_300_800_000 else { throw WireError.invalidFrame }
            return Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        }

        let seq = try integer("seq", minimum: 1)
        let start = try date("startedAt"), update = try date("updatedAt")
        let end = object["endedAt"] == nil ? nil : try date("endedAt")
        let received = try integer("bytesReceived"), total = try integer("totalBytes", minimum: -1)
        let estimate = object["eta"] is NSNull ? nil : try date("eta")
        let paused = try flag("paused"), resumable = try flag("canResume")
        let cancelled = try flag("cancelled"), exists = try flag("exists")
        guard !cancelled || state == "interrupted" else { throw WireError.invalidFrame }

        let outcome: ActivityState
        var title = "Download"
        var eta: Date?
        var action: ActivityAction?
        var progress = total > 0 ? min(1, Double(received) / Double(total)) : nil
        switch state {
        case "complete":
            outcome = .succeeded
            progress = 1
            let completion = end ?? update
            if exists, completion <= now, now < completion.addingTimeInterval(DownloadInfo.revealLifetime) {
                action = ActivityAction(kind: "revealInFinder")
            }
        case "in_progress":
            outcome = .running
            if paused {
                title = "Download paused"
            } else if !resumable, total > 0, let estimate, estimate > now, estimate > update {
                eta = estimate
            }
        case "interrupted":
            if cancelled {
                outcome = .cancelled
            } else if resumable || paused {
                outcome = .running
                title = paused ? "Download paused" : "Download interrupted"
            } else {
                outcome = .failed
            }
        default:
            throw WireError.invalidFrame
        }
        if let end {
            guard outcome != .running, start <= end, end <= update else { throw WireError.invalidFrame }
        }
        let info = DownloadInfo(isLarge: max(received, total) > 50_000_000, paused: paused,
                                interrupted: state == "interrupted", endedAt: end,
                                total: total > 0 ? Int64(total) : nil, received: Int64(received))
        return Activity(source: source, id: id, seq: seq, title: safeName(object["fileName"]) ?? title,
                        state: outcome, progress: progress, eta: eta, startedAt: start, updatedAt: update,
                        action: action, download: info)
    }
}
