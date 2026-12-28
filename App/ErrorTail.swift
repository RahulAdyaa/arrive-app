import Foundation
import ArriveIPC

/// Only explicit CLI captures can supply an error preview. Never follow links.
enum ErrorTail {
    private static let lifetime: time_t = 24 * 60 * 60

    private static func isPrivateCapture(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() &&
            info.st_mode & 0o777 == 0o600 && info.st_nlink == 1
    }

    private static func path(id: String, paths: HubPaths?) -> String? {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else { return nil }
        return paths?.directory.appendingPathComponent("stderr-\(id).txt").path
    }

    private static func withPrivateCapture<Result>(
        id: String, paths: HubPaths?, _ body: (Int32) -> Result?
    ) -> Result? {
        guard let name = path(id: id, paths: paths) else { return nil }
        let fd = open(name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, isPrivateCapture(info),
              info.st_mtimespec.tv_sec > time(nil) - lifetime,
              info.st_size > 0, info.st_size <= 16384 else { return nil }
        return body(fd)
    }

    /// Only inspect metadata when deciding whether to offer View Log.
    static func isAvailable(id: String, paths: HubPaths?) -> Bool {
        withPrivateCapture(id: id, paths: paths) { _ in true } ?? false
    }

    static func read(id: String, paths: HubPaths?) -> String? {
        withPrivateCapture(id: id, paths: paths) { fd in
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard let data = try? file.read(upToCount: 16384), !data.isEmpty else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func remove(id: String, paths: HubPaths?) {
        guard let name = path(id: id, paths: paths) else { return }
        _ = unlink(name)
    }

    static func prune(_ paths: HubPaths) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: paths.directory.path) else { return }
        for name in names where name.hasPrefix("stderr-") && name.hasSuffix(".txt") {
            let id = String(name.dropFirst(7).dropLast(4))
            var info = stat()
            guard let path = path(id: id, paths: paths), lstat(path, &info) == 0,
                  isPrivateCapture(info), info.st_mtimespec.tv_sec <= time(nil) - lifetime else { continue }
            remove(id: id, paths: paths)
        }
    }
}

/// The per-job clock stops when idle. Captures still expire while Arrive sits
/// in the menu bar, so use an independent, infrequent maintenance timer.
final class ErrorTailMaintenance {
    private let queue = DispatchQueue(label: "arrive.capture.cleanup", qos: .utility)
    private let timer: DispatchSourceTimer
    private let paths: HubPaths

    init(paths: HubPaths, interval: DispatchTimeInterval = .seconds(3600)) {
        self.paths = paths
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { Self.prune(paths) }
        timer.schedule(deadline: .now(), repeating: interval)
        timer.resume()
    }

    func didWake() {
        queue.async { [paths] in Self.prune(paths) }
    }

    private static func prune(_ paths: HubPaths) {
        ErrorTail.prune(paths)
        RunContext.prune(paths: paths)
    }

    deinit { timer.cancel() }
}
