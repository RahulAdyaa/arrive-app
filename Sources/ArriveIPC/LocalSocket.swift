import Darwin
import Foundation
import HubCore

enum LocalSocket {
    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HubError.system(errno) }
        do {
            try configure(fd)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func ignoreBrokenPipe(_ fd: Int32) -> Bool {
        var yes: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0
    }

    static func configure(_ fd: Int32, writes: Bool = true) throws {
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              !writes || ignoreBrokenPipe(fd)
        else { throw HubError.system(errno) }
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid = uid_t.max
        var gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw HubError.wrongPeer }
    }

    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1 else { return nil }
        return pid
    }

    static func at(_ path: String, perform: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw HubError.pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            bytes.withUnsafeBytes { target.copyMemory(from: $0) }
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                perform($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func connect(to paths: HubPaths, at path: String? = nil, before deadline: TimeInterval) throws -> Int32 {
        let target = path ?? paths.socketPath
        guard let identity = try paths.socketIdentity(at: target) else { throw HubError.disconnected }
        let fd = try make()
        do {
            if try at(target, perform: { Darwin.connect(fd, $0, $1) }) != 0 {
                guard errno == EINPROGRESS else { throw HubError.disconnected }
                try wait(fd, for: POLLOUT, before: deadline)
                var code: Int32 = 0
                var length = socklen_t(MemoryLayout.size(ofValue: code))
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0, code == 0
                else { throw HubError.disconnected }
            }
            try verifyPeer(fd)
            guard try paths.socketIdentity(at: target) == identity else { throw HubError.disconnected }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func wait(_ fd: Int32, for events: Int32, before deadline: TimeInterval) throws {
        var item = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let remaining = deadline - now
            guard remaining > 0 else { throw HubError.timeout }
            let count = poll(&item, 1, Int32(ceil(remaining * 1_000)))
            if count > 0, item.revents & item.events != 0 { return }
            if count == 0 { throw HubError.timeout }
            if count < 0, errno == EINTR { continue }
            throw HubError.disconnected
        }
    }

    static func sendFrame(_ fd: Int32, _ data: Data, limit: Int = Wire.maxFrameBytes, before deadline: TimeInterval) throws {
        guard data.count <= limit, !data.contains(10) else { throw HubError.invalidFrame }
        var line = data
        line.append(10)
        try line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                guard now < deadline else { throw HubError.timeout }
                let n = Darwin.send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EAGAIN {
                    try wait(fd, for: POLLOUT, before: deadline)
                } else if n == 0 || errno != EINTR {
                    throw HubError.disconnected
                }
            }
        }
    }

    /// Leave everything after the first LF in the socket. An invoke and an
    /// ack may arrive in one write, and poll() must still see the next frame.
    static func readReply(_ fd: Int32, before deadline: TimeInterval) throws -> [String: Any] {
        try Wire.checkFrame(readLine(fd, limit: Wire.maxFrameBytes, before: deadline))
    }

    static func readLine(_ fd: Int32, limit: Int, before deadline: TimeInterval) throws -> Data {
        var frame = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            try wait(fd, for: POLLIN, before: deadline)
            let available = recv(fd, &buffer, buffer.count, MSG_PEEK)
            if available < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard available > 0 else { throw HubError.disconnected }
            let count = buffer.prefix(available).firstIndex(of: 10).map { $0 + 1 } ?? available
            let n = recv(fd, &buffer, count, 0)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw HubError.disconnected }
            frame.append(buffer, count: n)
            if frame.last == 10 {
                frame.removeLast()
                guard (1...limit).contains(frame.count) else { throw HubError.invalidFrame }
                return frame
            }
            guard frame.count <= limit else { throw HubError.invalidFrame }
        }
    }
}
