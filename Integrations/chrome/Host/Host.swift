import ArriveIPC
import Darwin
import Foundation
import HubCore

/// Chrome uses native-endian 32-bit lengths, unlike the hub's JSON lines.
/// Both directions fit in v1's size limit. Assemble only one frame at a time.
struct NativeFrames {
    private var buffer = Data()
    private var length: Int?

    mutating func feed(_ bytes: ArraySlice<UInt8>, deliver: (Data) throws -> Void) throws {
        for byte in bytes {
            buffer.append(byte)
            if let length {
                if buffer.count == length {
                    try deliver(buffer)
                    buffer.removeAll(keepingCapacity: true)
                    self.length = nil
                }
            } else if buffer.count == 4 {
                let size = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                guard (1...Wire.maxFrameBytes).contains(size) else { throw WireError.invalidFrame }
                length = size
                buffer.removeAll(keepingCapacity: true)
            }
        }
    }

    var incomplete: Bool { length != nil || !buffer.isEmpty }

    static func encode(_ object: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard data.count <= Wire.maxFrameBytes else { throw WireError.invalidFrame }
        var frame = withUnsafeBytes(of: UInt32(data.count)) { Data($0) }
        frame.append(data)
        return frame
    }
}

@main
enum NativeHost {
    static let origin = "chrome-extension://npgkbkakmekgkmcephclegfddnppdkdd/"

    static func accepts(_ arguments: [String]) -> Bool {
        arguments.count >= 2 && arguments[1] == origin
    }

    static func main() {
        guard accepts(CommandLine.arguments) else { exit(EXIT_FAILURE) }
        // Only native messages may appear on stdout. Never echo credentials,
        // browser-supplied content or paths, including on parsing errors.
        do { try serve() }
        catch { exit(EXIT_FAILURE) }
    }

    private static func reply(_ message: [String: Any]) throws {
        try FileHandle.standardOutput.write(contentsOf: NativeFrames.encode(message))
    }

    private static func serve() throws {
        // HubClient admits only requested reveals matching its current
        // connection's accepted offers. The extension alone owns download IDs.
        let client = HubClient(paths: try HubPaths(), source: Download.source, onInvoke: { id, seq in
            do {
                try reply(["v": 1, "type": "invoke", "kind": "revealInFinder", "id": id, "seq": seq])
            } catch { exit(EXIT_FAILURE) }
        })
        defer { client.close() }
        var input = NativeFrames()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            // A pending Finder click must be handled even with no active
            // downloads, or when only part of a native message has arrived.
            var descriptors = [
                pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                pollfd(fd: client.connectedFileDescriptor ?? -1, events: Int16(POLLIN), revents: 0)
            ]
            let ready = poll(&descriptors, 2, -1)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw HubError.disconnected }
            if descriptors[1].revents != 0 {
                guard descriptors[1].revents & Int16(POLLIN) != 0 else { throw HubError.disconnected }
                try client.readInvocation()
            }
            guard descriptors[0].revents != 0 else { continue }
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            if count == 0 && !input.incomplete { return }
            guard count > 0 else { throw WireError.invalidFrame }
            try input.feed(buffer.prefix(count)) { data in
                let job = try Download.activity(data)
                let applied = try client.send(job)
                try reply(["v": 1, "type": "ack", "id": job.id, "seq": job.seq,
                           "result": applied ? "applied" : "ignored"])
            }
        }
    }
}
