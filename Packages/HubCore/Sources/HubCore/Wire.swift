import Foundation

public enum WireError: Error, Equatable {
    case invalidFrame
    case invalidActivity
    case changedStart
}

public enum Wire {
    public static let maxFrameBytes = 16_384

    public static func validSource(_ source: String) -> Bool {
        let bytes = source.utf8
        guard (1...64).contains(bytes.count), let first = bytes.first, (97...122).contains(first)
        else { return false }
        return bytes.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 95 || $0 == 45
        }
    }

    /// Takes exactly one frame without its LF. Check this before dispatching
    /// hello/ready/activity so a bad envelope can close the connection.
    public static func checkFrame(_ data: Data) throws -> [String: Any] {
        guard (1...maxFrameBytes).contains(data.count),
              String(data: data, encoding: .utf8) != nil,
              data.allSatisfy({ $0 >= 32 || $0 == 9 }),
              data.first(where: { $0 != 32 && $0 != 9 }) == 123
        else { throw WireError.invalidFrame }

        try checkKeys(data)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              integer(object["v"]) == 1,
              let type = object["type"] as? String, !type.isEmpty
        else { throw WireError.invalidFrame }
        return object
    }

    public static func decodeActivity(_ data: Data, source: String) throws -> Activity {
        let frame = try checkFrame(data)
        guard integer(frame["seq"]) != nil, frame["source"] as? String == source,
              let activity = try? JSONDecoder().decode(Activity.self, from: data)
        else { throw WireError.invalidActivity }
        return activity
    }

    // Foundation bridges both booleans and fractional JSON numbers to NSNumber.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              ["i", "q", "s", "l", "I", "Q", "S", "L"].contains(String(cString: number.objCType))
        else { return nil }
        return Int(exactly: number)
    }

    /// Foundation discards repeated JSON keys and tolerates trailing commas.
    /// Scan string boundaries before decoding, tracking keys per nested object.
    /// Comparing decoded strings also catches an escaped duplicate such as \u0076.
    private static func checkKeys(_ data: Data) throws {
        let bytes = Array(data)
        let decoder = JSONDecoder()
        var keys: [Set<String>] = []
        var depth = 0
        var index = 0
        var previous: UInt8 = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 9, 32: continue
            case 123, 91: // { or [
                depth += 1
                // Mirror Foundation's nesting bound before entering its recursive parser.
                guard depth <= 512 else { throw WireError.invalidFrame }
                if byte == 123 { keys.append([]) }
            case 125, 93: // } or ]
                guard depth > 0, previous != 44 else { throw WireError.invalidFrame }
                depth -= 1
                if byte == 125, keys.popLast() == nil { throw WireError.invalidFrame }
            case 34: // quoted value or key
                let start = index - 1
                while index < bytes.count, bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { throw WireError.invalidFrame }
                index += 1
                let end = index
                while index < bytes.count, bytes[index] == 9 || bytes[index] == 32 { index += 1 }
                if index < bytes.count, bytes[index] == 58 {
                    guard !keys.isEmpty,
                          let key = try? decoder.decode(String.self, from: Data(bytes[start..<end])),
                          keys[keys.count - 1].insert(key).inserted
                    else { throw WireError.invalidFrame }
                }
            default: break
            }
            previous = byte
        }
        guard depth == 0 else { throw WireError.invalidFrame }
    }
}
