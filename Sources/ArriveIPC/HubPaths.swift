import Darwin
import Foundation
import HubCore

/// Diagnostics intentionally never include credentials or producer data.
public enum HubError: Error, LocalizedError {
    case unsafeDirectory, pathTooLong, unsafeFile, addressInUse
    case invalidSource, notPaired, wrongPeer, invalidFrame, invalidActivity
    case timeout, disconnected, system(Int32)

    public var errorDescription: String? {
        switch self {
        case .unsafeDirectory: return "Other people on this Mac can change a folder that Arrive’s own folder is in. Only you should be able to write to your home folder."
        case .pathTooLong: return "The Arrive socket path is too long for macOS."
        case .unsafeFile: return "Arrive found an unexpected file, owner or permission."
        case .addressInUse: return "Another process is using the Arrive socket."
        case .invalidSource: return "Invalid Arrive source name."
        case .notPaired: return "This source is not paired with Arrive."
        case .wrongPeer: return "The socket peer belongs to another user."
        case .invalidFrame: return "Invalid Arrive protocol frame."
        case .invalidActivity: return "Arrive rejected the activity."
        case .timeout: return "Arrive did not respond in time."
        case .disconnected: return "Arrive is unavailable or closed the connection."
        case .system(let code): return String(cString: strerror(code))
        }
    }
}

/// The source already travels in the v1 handshake and every activity. Give
/// the observer its own identity so reconnects and terminal-first delivery
/// preserve the distinction without adding fields or sharing arguments.
public enum TerminalSource: String, Sendable {
    case run = "cli"
    case zsh = "cli.zsh"
}

/// The app and independent CLI processes always resolve the same location.
/// A test or a separate profile may specify an absolute, private ARRIVE_HOME.
public struct HubPaths: Sendable {
    public let directory: URL
    public var socketPath: String { directory.appendingPathComponent("hub.sock").path }
    public var mediaSocketPath: String { directory.appendingPathComponent("med.sock").path }
    var agentSocketPath: String { directory.appendingPathComponent("agt.sock").path }
    private var agentKeyPath: String { directory.appendingPathComponent("agent-v1.key").path }
    private var mediaKeyPath: String { directory.appendingPathComponent("media-v1.key").path }

    public init() throws { try self.init(createDirectory: true) }

    init(createDirectory: Bool) throws {
        if let path = ProcessInfo.processInfo.environment["ARRIVE_HOME"] {
            guard path.hasPrefix("/") else { throw HubError.unsafeDirectory }
            try self.init(directory: URL(fileURLWithPath: path, isDirectory: true), create: createDirectory)
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            try self.init(directory: home.appendingPathComponent("Library/Application Support/Arrive"),
                          create: createDirectory)
        }
    }

    public init(directory: URL) throws { try self.init(directory: directory, create: true) }

    private init(directory: URL, create: Bool) throws {
        let path = directory.path
        guard directory.isFileURL, path.first == "/", path != "/",
              !path.utf8.contains(0), !directory.pathComponents.contains("..") else {
            throw HubError.unsafeDirectory
        }
        self.directory = directory
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard socketPath.utf8.count < capacity, mediaSocketPath.utf8.count < capacity else {
            throw HubError.pathTooLong
        }

        // Permit shared sticky system temp directories. No other writable ancestor
        // or symlink may redirect the endpoint into somebody else's directory.
        var ancestor = ""
        for component in directory.pathComponents.dropFirst().dropLast() {
            ancestor += "/" + component
            var info = stat()
            guard lstat(ancestor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  Self.isSafeParent(mode: info.st_mode, uid: info.st_uid, gid: info.st_gid, me: geteuid())
            else { throw HubError.unsafeDirectory }
        }
        if create && mkdir(path, 0o700) != 0 && errno != EEXIST { throw HubError.system(errno) }
        try checkDirectory()
    }

    /// Group 80 are this Mac's administrators, who can change every folder of
    /// root's anyway. The top of another disk with a home folder may be theirs.
    static func isSafeParent(mode: mode_t, uid: uid_t, gid: gid_t, me: uid_t) -> Bool {
        guard uid == 0 || uid == me else { return false }
        return mode & 0o022 == 0 || uid == 0 && (mode & S_ISVTX != 0 || gid == 80 && mode & 0o002 == 0)
    }

    func checkDirectory() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw HubError.unsafeDirectory
        }
    }

    /// Re-pairing rotates the secret, which invalidates already-open sessions.
    public func pair(_ source: String) throws {
        guard !source.hasPrefix("arrive.") else { throw HubError.invalidSource }
        try writeCredential(source, revoked: false)
    }

    /// A private empty file records explicit revocation even across app restarts.
    public func revoke(_ source: String) throws {
        try writeCredential(source, revoked: true)
    }

    // A named activity always resolves to a .token file, including
    // "chrome.media". Only this explicit path can pair browser playback.
    public func pairMedia() throws { try writeCredential(at: mediaKeyPath, revoked: false) }
    public func revokeMedia() throws { try writeCredential(at: mediaKeyPath, revoked: true) }
    func mediaToken() throws -> String { try readCredential(at: mediaKeyPath) }

    func rotateAgentKey() throws { try writeCredential(at: agentKeyPath, revoked: false) }
    func agentToken() throws -> String { try readCredential(at: agentKeyPath) }

    func bootstrapCLI() throws {
        // An existing empty file is an explicit revocation. The old CLI
        // credential covered both paths, so carry that choice across the split.
        let run = TerminalSource.run.rawValue
        let zsh = TerminalSource.zsh.rawValue
        if try privateFile(tokenPath(run)) == nil {
            try writeCredential(run, revoked: false, onlyIfMissing: true)
        }
        if try privateFile(tokenPath(zsh)) == nil {
            let wasRevoked = try privateFile(tokenPath(run))?.seekToEnd() == 0
            try writeCredential(zsh, revoked: wasRevoked, onlyIfMissing: true)
        }
    }

    private func tokenPath(_ source: String) throws -> String {
        guard Wire.validSource(source) else { throw HubError.invalidSource }
        return directory.appendingPathComponent(source + ".token").path
    }

    /// Opening with NOFOLLOW_ANY also rejects symlinks in intermediate components.
    func privateFile(_ path: String, create: Bool = false) throws -> FileHandle? {
        try checkDirectory()
        let access = create ? (O_RDWR | O_CREAT) : O_RDONLY
        let fd = open(path, access | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY, 0o600)
        if fd < 0 {
            if !create && errno == ENOENT { return nil }
            throw HubError.unsafeFile
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o777 == 0o600 else { throw HubError.unsafeFile }
        return handle
    }

    func token(_ source: String) throws -> String {
        try readCredential(at: tokenPath(source))
    }

    private func readCredential(at path: String) throws -> String {
        guard let file = try privateFile(path),
              let bytes = try file.read(upToCount: 65), bytes.count == 64,
              bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw HubError.notPaired
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func writeCredential(_ source: String, revoked: Bool, onlyIfMissing: Bool = false) throws {
        try writeCredential(at: tokenPath(source), revoked: revoked, onlyIfMissing: onlyIfMissing)
    }

    private func writeCredential(at path: String, revoked: Bool, onlyIfMissing: Bool = false) throws {
        _ = try privateFile(path)
        let staging = directory.appendingPathComponent("." + UUID().uuidString).path
        let fd = open(staging, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw HubError.system(errno) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlink(staging) }
        if !revoked {
            var bytes = [UInt8](repeating: 0, count: 32)
            bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            let token = bytes.map { String(format: "%02x", $0) }.joined()
            try file.write(contentsOf: Data(token.utf8))
        }
        try file.close()
        // Install the entire credential atomically. Bootstrap must never undo
        // a simultaneous explicit pairing or revocation.
        if renamex_np(staging, path, onlyIfMissing ? UInt32(RENAME_EXCL) : 0) != 0 {
            if onlyIfMissing && errno == EEXIST { return }
            throw HubError.system(errno)
        }
    }

    static func matches(_ token: String, expected: String?) -> Bool {
        guard let expected, token.utf8.count == expected.utf8.count else { return false }
        return zip(token.utf8, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    func socketIdentity(at path: String? = nil) throws -> String? {
        try checkDirectory()
        var info = stat()
        if lstat(path ?? socketPath, &info) != 0 {
            if errno == ENOENT { return nil }
            throw HubError.system(errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o600 else { throw HubError.unsafeFile }
        let birth = info.st_birthtimespec
        return "\(info.st_dev)-\(info.st_ino)-\(birth.tv_sec)-\(birth.tv_nsec)"
    }
}
