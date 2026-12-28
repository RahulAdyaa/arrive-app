import ArriveIPC
import Darwin
import Foundation

/// The extension can send only worker frames. The socket handshake and
/// its pairing credential are never accepted from or sent to stdio.
@main
enum MediaHost {
    static let origin = "chrome-extension://npgkbkakmekgkmcephclegfddnppdkdd/"

    static func main() {
        guard CommandLine.arguments.dropFirst().first == origin else { exit(EXIT_FAILURE) }
        signal(SIGPIPE, SIG_IGN)
        do { try serve() }
        catch { exit(EXIT_FAILURE) }
    }

    private static func serve() throws {
        let client = try MediaClient(paths: HubPaths())
        let flags = fcntl(STDOUT_FILENO, F_GETFL)
        guard flags >= 0, fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw HubError.disconnected
        }
        var input = MediaInput()
        var bytes = [UInt8](repeating: 0, count: MediaWire.maxFrameBytes)
        while true {
            var items = [
                pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                pollfd(fd: client.descriptor, events: Int16(POLLIN), revents: 0)
            ]
            let ready = poll(&items, 2, input.started == nil ? -1 : 450)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw HubError.disconnected }
            // Honor a replacement or clear before a simultaneous click.
            if items[0].revents != 0 {
                let count = read(STDIN_FILENO, &bytes, bytes.count)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if count == 0 && input.started == nil { return }
                guard count > 0 else { throw HubError.invalidFrame }
                try input.feed(bytes.prefix(count), deliver: client.forward)
            }
            if let started = input.started, ContinuousClock.now >= started + .milliseconds(450) {
                throw HubError.timeout
            }
            if items[1].revents != 0 {
                guard items[1].revents & Int16(POLLIN) != 0 else { throw HubError.disconnected }
                if let command = try client.readCommand() { try emit(command) }
            }
        }
    }

    private static func emit(_ command: Data) throws {
        var message = withUnsafeBytes(of: UInt32(command.count)) { Data($0) }
        message.append(command)
        // A single short command fits in PIPE_BUF. Never accumulate a queue
        // of clicks if a suspended or disconnected browser cannot read.
        let written = message.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress!, $0.count) }
        guard written == message.count else { throw HubError.disconnected }
    }
}

/// One native-endian length and a bounded body, possibly split over many
/// reads. A half-finished message does not block the reverse direction.
struct MediaInput {
    private(set) var started: ContinuousClock.Instant?
    private var length: Int?
    private var partial = Data()

    mutating func feed(_ bytes: ArraySlice<UInt8>, deliver: (Data, ContinuousClock.Instant) throws -> Void) throws {
        let arrived = ContinuousClock.now
        for byte in bytes {
            if started == nil { started = arrived }
            partial.append(byte)
            if let length {
                if partial.count == length {
                    try deliver(partial, started ?? arrived)
                    partial.removeAll(keepingCapacity: true)
                    self.length = nil
                    started = nil
                }
            } else if partial.count == 4 {
                let size = partial.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
                guard (1...MediaWire.maxFrameBytes).contains(size) else { throw HubError.invalidFrame }
                length = size
                partial.removeAll(keepingCapacity: true)
            }
        }
    }
}
