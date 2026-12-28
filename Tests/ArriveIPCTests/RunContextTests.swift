import ArriveIPC
import Darwin
import Foundation
import HubCore
import Testing

private struct ContextFixture {
    let paths: HubPaths
    let key = ActivityKey(source: "cli", id: UUID().uuidString.lowercased())
    var file: URL { paths.directory.appendingPathComponent("runcontext-cli-\(key.id)") }

    init() throws {
        paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-ctx-" + UUID().uuidString))
    }

    func open(_ key: ActivityKey) -> RunContext? {
        RunContext(key: key, command: "/usr/bin/make", directory: "/work/alpha", paths: paths)
    }
}

@Test func runContextSeparatesBasenameAndWorkingDirectory() {
    let hash = RunContext.digest(command: "make", directory: "/work/alpha")
    #expect(hash == "8b4b12c03d1b726f8ac4c832a8a494bc227a1f11028f891aff4695529ffab378")
    #expect(hash == RunContext.digest(command: "/usr/bin/make", directory: "/work/alpha"))
    #expect(hash != RunContext.digest(command: "make", directory: "/work/beta"))
    #expect(hash != RunContext.digest(command: "swift", directory: "/work/alpha"))
}

@Test func runContextDistinguishesTasksWithoutHashingRawArguments() {
    func key(_ name: String, _ arguments: String...) -> String {
        RunContext.digest(command: name, arguments: arguments, directory: "/work/alpha")
    }
    #expect(key("npm", "test") != key("npm", "install"))
    #expect(key("npm", "run", "test") != key("npm", "run", "build"))
    #expect(key("npm", "run", "build", "target") == key("npm", "run", "build"))
    #expect(key("npm", "install", "library") == key("npm", "install"))
    #expect(key("make") != key("make", "clean"))
    #expect(key("make") == key("make", "-j8"))
    #expect(key("make", "-j", "8", "clean") == key("make", "clean"))
    #expect(key("git", "clone", "https://example.org/project") == key("git", "clone"))
    #expect(key("git", "-C", "/work", "status") == key("git", "status"))
    #expect(key("sleep", "5") == key("sleep", "7"))
    #expect(key("sh", "-c", "private") == key("sh"))
    #expect(key("curl", "-H", "private") == key("curl"))
    #expect(key("make", "--token", "private") == key("make"))
    for argument in ["42", "file.o", "sub/path", "host:port", "KEY=value", "user@host", "quoted words"] {
        #expect(key("make", argument) == key("make"))
    }
}

@Test func runContextResolvesLaunchersAndModuleNames() {
    func key(_ name: String, _ arguments: String...) -> String {
        RunContext.digest(command: name, arguments: arguments, directory: "/work/alpha")
    }
    let build = key("npm", "run", "build")
    #expect(key("sudo", "-u", "user", "/bin/npm", "run", "build") == build)
    #expect(key("env", "-i", "MODE=production", "npm", "run", "build") == build)
    #expect(key("time", "-p", "nice", "-n", "5", "npm", "run", "build") == build)
    #expect(key("npx", "--yes", "vite", "build") == key("vite", "build"))
    #expect(key("bunx", "vite", "build") == key("vite", "build"))
    #expect(key("python3.13", "-u", "-m", "pytest", "file.py") == key("pytest"))
    #expect(key("python", "-m", "pip", "install") == key("pip", "install"))
    #expect(key("python", "-m", "package.task") != key("python", "-m", "package.other"))
    #expect(key("python", "-c", "code") == key("python"))
    #expect(RunContext.signature(command: "npm", arguments: ["run", "build"]) ==
            "c8d49addd118b8c46c5745955c3053521e0223c5784b346fbc52f4bc26e0bdd8")
}

@Test func runContextSurvivesReconnectionAndSeparatesSources() throws {
    let f = try ContextFixture()
    defer { try? FileManager.default.removeItem(at: f.paths.directory) }
    let cli = try #require(f.open(f.key))
    let zsh = ActivityKey(source: "cli.zsh", id: f.key.id)
    #expect(RunContext.read(for: zsh, paths: f.paths) == nil)
    let observer = try #require(f.open(zsh))
    let expected = RunContext.digest(command: "make", directory: "/work/alpha")
    let meta = try FileManager.default.attributesOfItem(atPath: f.file.path)
    #expect(meta[.posixPermissions] as? Int == 0o600)
    #expect(try Data(contentsOf: f.file) == Data(expected.utf8))
    #expect(f.open(f.key) == nil)
    #expect(RunContext.read(for: f.key, paths: f.paths) == expected)
    RunContext.prune(paths: f.paths)
    #expect(RunContext.read(for: f.key, paths: f.paths) == expected)
    cli.close()
    cli.close()
    #expect(RunContext.read(for: f.key, paths: f.paths) == nil)
    #expect(RunContext.read(for: zsh, paths: f.paths) == expected)
    observer.close()
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.paths.directory.path).isEmpty)
}

@Test func runContextRejectsUnexpectedIdentityPermissionsLinksAndPayload() throws {
    let f = try ContextFixture()
    defer { try? FileManager.default.removeItem(at: f.paths.directory) }
    for key in [ActivityKey(source: "third.party", id: f.key.id),
                ActivityKey(source: "cli", id: "../unsafe"),
                ActivityKey(source: "cli", id: "B0302BE2-D0B4-423F-9F44-59F8C138AE2B")] {
        #expect(f.open(key) == nil)
        #expect(RunContext.read(for: key, paths: f.paths) == nil)
    }
    let context = try #require(f.open(f.key))
    defer { context.close() }
    try #require(chmod(f.file.path, 0o644) == 0)
    #expect(RunContext.read(for: f.key, paths: f.paths) == nil)
    try #require(chmod(f.file.path, 0o600) == 0)
    let alias = f.paths.directory.appendingPathComponent("alias")
    try FileManager.default.linkItem(at: f.file, to: alias)
    #expect(RunContext.read(for: f.key, paths: f.paths) == nil)
    try FileManager.default.removeItem(at: alias)
    let writer = try FileHandle(forWritingTo: f.file)
    defer { try? writer.close() }
    for payload in [String(repeating: "f", count: 65), String(repeating: "G", count: 64), "abcdef"] {
        try writer.truncate(atOffset: 0)
        try writer.write(contentsOf: Data(payload.utf8))
        #expect(RunContext.read(for: f.key, paths: f.paths) == nil)
    }
}

@Test func runContextCleanupPreservesReplacementsAndCollectsAbandonedLeases() throws {
    let f = try ContextFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: f.paths.directory) }
    let context = try #require(f.open(f.key))
    let other = f.paths.directory.appendingPathComponent("runcontext-other-\(f.key.id)")
    try fm.moveItem(at: f.file, to: other)
    try fm.createSymbolicLink(at: f.file, withDestinationURL: other)
    #expect(f.open(f.key) == nil)
    #expect(RunContext.read(for: f.key, paths: f.paths) == nil)
    context.close()
    RunContext.prune(paths: f.paths)
    #expect(try fm.destinationOfSymbolicLink(atPath: f.file.path) == other.path)
    try fm.removeItem(at: f.file)
    try fm.copyItem(at: other, to: f.file)
    // A real context left behind after an abrupt exit has no writer lock.
    #expect(RunContext.read(for: f.key, paths: f.paths) == nil)
    RunContext.prune(paths: f.paths)
    #expect(!fm.fileExists(atPath: f.file.path))
    #expect(fm.fileExists(atPath: other.path))
}
