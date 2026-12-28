import ArriveIPC
import Darwin
import Foundation

/// Anchor all operations to the verified directory descriptor. Never follow
/// links or replace a file that does not have the expected owner and mode.
struct PrivateStateFile: Sendable {
    enum ReadError: Error { case exceedsLimit }

    let directory: URL
    enum Kind: String, Sendable {
        case durations = "durations-v2"
        case clocks = "clocks-v1"
        case stopwatch = "stopwatch-v1"
    }

    let kind: Kind
    private var name: String { kind.rawValue + ".json" }
    private var staging: String { "." + kind.rawValue + ".new" }

    private func withDirectory<T>(_ body: (Int32) throws -> T) throws -> T {
        let dir = open(directory.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_DIRECTORY)
        guard dir >= 0 else { throw HubError.unsafeDirectory }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 else { throw HubError.unsafeDirectory }
        return try body(dir)
    }

    private func existing(_ name: String, at dir: Int32) throws -> FileHandle? {
        let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw HubError.unsafeFile
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600,
              info.st_nlink == 1 else { throw HubError.unsafeFile }
        return file
    }

    func read(limit: Int) throws -> Data? {
        try withDirectory { dir in
            if kind == .durations {
                // Retire only verified files. Old samples cannot be split per task.
                try? remove(".durations-v1.new", at: dir)
                try? remove("durations-v1.json", at: dir)
            }
            guard let file = try existing(name, at: dir) else { return nil }
            let data = try file.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw ReadError.exceedsLimit }
            return data
        }
    }

    private func remove(_ name: String, at dir: Int32) throws {
        if try existing(name, at: dir) != nil, unlinkat(dir, name, 0) != 0 {
            throw HubError.system(errno)
        }
    }

    func write(_ data: Data) throws {
        try withDirectory { dir in
            _ = try existing(name, at: dir)
            // A crash before rename can leave a previous private staging file.
            try remove(staging, at: dir)
            let fd = openat(dir, staging, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw HubError.system(errno) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try file.write(contentsOf: data)
                try file.close()
                guard renameat(dir, staging, dir, name) == 0 else { throw HubError.system(errno) }
            } catch {
                _ = unlinkat(dir, staging, 0)
                throw error
            }
        }
    }

    func clear() throws {
        try withDirectory { dir in
            try remove(staging, at: dir)
            try remove(name, at: dir)
            if kind == .durations {
                try remove(".durations-v1.new", at: dir)
                try remove("durations-v1.json", at: dir)
            }
        }
    }
}
