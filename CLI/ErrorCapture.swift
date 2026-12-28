import ArriveIPC
import Darwin
import Foundation

/// Optional stderr tee. The default path inherits stderr directly, including
/// its TTY behavior. The tail is kept in memory until the command fails.
final class ErrorCapture {
    private let pipe = Pipe()
    private let drained = DispatchSemaphore(value: 0)
    private var tail = Data()
    private var partialFirstLine = false
    private let capacity = 16_384

    func redirect(_ actions: inout posix_spawn_file_actions_t?) {
        let reader = pipe.fileHandleForReading.fileDescriptor
        let writer = pipe.fileHandleForWriting.fileDescriptor
        guard posix_spawn_file_actions_adddup2(&actions, writer, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, reader) == 0,
              posix_spawn_file_actions_addclose(&actions, writer) == 0 else {
            fail("could not prepare stderr capture", code: 126)
        }
    }

    func start() {
        try? pipe.fileHandleForWriting.close()
        signal(SIGPIPE, SIG_IGN)
        DispatchQueue.global().async {
            defer { self.drained.signal() }
            let reader = self.pipe.fileHandleForReading
            while let chunk = try? reader.read(upToCount: 8192), !chunk.isEmpty {
                try? FileHandle.standardError.write(contentsOf: chunk)
                self.tail.append(chunk)
                if self.tail.count > self.capacity {
                    let excess = self.tail.count - self.capacity
                    self.partialFirstLine = self.tail[self.tail.startIndex + excess - 1] != 0x0A
                    self.tail.removeFirst(excess)
                }
            }
        }
    }

    func finish(saveFor id: String?) {
        // A background descendant could still hold the write descriptor.
        guard drained.wait(timeout: .now() + 1) == .success,
              let id, !tail.isEmpty, let paths = try? HubPaths() else { return }
        if tail.last == 0x0A { tail.removeLast() }
        if partialFirstLine {
            if let newline = tail.firstIndex(of: 0x0A) {
                tail.removeSubrange(...newline)
            } else {
                // A single oversized line may start mid-scalar. Skip at most
                // three continuation bytes, then validate the remaining UTF-8.
                for _ in 0..<3 {
                    guard let byte = tail.first, byte & 0xC0 == 0x80 else { break }
                    tail.removeFirst()
                }
            }
        }
        let lines = tail.split(separator: 0x0A, omittingEmptySubsequences: false).suffix(20)
        let bytes = Data(lines.joined(separator: [0x0A]))
        // Binary stderr is not suitable for a text preview.
        guard !bytes.isEmpty, String(data: bytes, encoding: .utf8) != nil else { return }
        let file = paths.directory.appendingPathComponent("stderr-\(id).txt").path
        let fd = open(file, O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do { try handle.write(contentsOf: bytes) }
        catch { unlink(file) }
    }
}
