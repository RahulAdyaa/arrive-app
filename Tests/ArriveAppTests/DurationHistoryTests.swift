import ArriveIPC
import Darwin
import Foundation
import Testing
@testable import Arrive

private final class DurationProfile {
    let paths: HubPaths
    var file: URL { paths.directory.appendingPathComponent("durations-v2.json") }
    var staging: URL { paths.directory.appendingPathComponent(".durations-v2.new") }

    init() throws {
        paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-history-" + UUID().uuidString))
    }

    deinit { try? FileManager.default.removeItem(at: paths.directory) }

    func readEntries() throws -> [[String: Any]] {
        let data = try Data(contentsOf: file)
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }
}

private func testDigest(_ index: Int) -> String { String(format: "%064x", index) }

@Test @MainActor func durationHistoryRetiresOnlyPrivateV1Files() throws {
    let profile = try DurationProfile()
    let old = profile.paths.directory.appendingPathComponent("durations-v1.json")
    let oldStage = profile.paths.directory.appendingPathComponent(".durations-v1.new")
    let bytes = Data(#"[{"digest":"\#(testDigest(0))","seconds":[1,2,3]}]"#.utf8)
    for url in [old, oldStage] {
        try bytes.write(to: url)
        try #require(chmod(url.path, 0o600) == 0)
    }
    let history = DurationHistory(paths: profile.paths)
    #expect(history.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(!FileManager.default.fileExists(atPath: oldStage.path))
    for _ in 1...3 { history.record(success: 9, for: testDigest(0)) }
    history.flush()
    try FileManager.default.createSymbolicLink(at: old, withDestinationURL: profile.file)
    let restored = DurationHistory(paths: profile.paths)
    #expect(restored.usualDuration(for: testDigest(0)) == 9)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: old.path) == profile.file.path)
}

@Test @MainActor func durationHistoryMedianUsesLastTenValidSuccesses() throws {
    let profile = try DurationProfile()
    let history = DurationHistory(paths: profile.paths)
    let key = testDigest(0)
    for value: Double in [0, -1, .infinity, .nan] { history.record(success: value, for: key) }
    history.record(success: 5, for: "/private/project")
    history.record(success: 5, for: String(repeating: "z", count: 64))
    #expect(history.isEmpty)
    history.record(success: 900, for: key)
    history.record(success: 3, for: key)
    #expect(history.usualDuration(for: key) == nil)
    history.record(success: 5, for: key)
    #expect(history.usualDuration(for: key) == 5)
    history.record(success: 7, for: key)
    #expect(history.usualDuration(for: key) == 6)
    for seconds in 1...10 { history.record(success: Double(seconds), for: key) }
    history.flush()
    #expect(history.usualDuration(for: key) == 5.5)
    let restored = DurationHistory(paths: profile.paths)
    #expect(restored.usualDuration(for: key) == 5.5)
    #expect(restored.usualDuration(for: testDigest(1)) == nil)

    let entries = try profile.readEntries()
    try #require(entries.count == 1)
    #expect(Set(entries[0].keys) == ["digest", "seconds"])
    #expect(entries[0]["digest"] as? String == key)
    #expect(entries[0]["seconds"] as? [Int] == Array(1...10))
    var info = stat()
    try #require(lstat(profile.file.path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(info.st_uid == geteuid() && info.st_nlink == 1)
}

@Test @MainActor func durationHistoryEvictsLeastRecentlyUpdatedKeyAcrossRestarts() throws {
    let profile = try DurationProfile()
    let first = DurationHistory(paths: profile.paths)
    for i in 0..<500 {
        for _ in 0..<3 { first.record(success: 5, for: testDigest(i)) }
    }
    first.flush()
    let next = DurationHistory(paths: profile.paths)
    next.record(success: 10, for: testDigest(0))
    #expect(next.usualDuration(for: testDigest(1)) == 5)
    next.record(success: 11, for: testDigest(500))
    next.flush()
    let restored = DurationHistory(paths: profile.paths)
    #expect(restored.usualDuration(for: testDigest(0)) == 5)
    #expect(restored.usualDuration(for: testDigest(1)) == nil)
    #expect(restored.usualDuration(for: testDigest(2)) == 5)
    let entries = try profile.readEntries()
    #expect(entries.count == 500)
    #expect(entries.last?["digest"] as? String == testDigest(500))
}

@Test @MainActor func durationHistoryClearDrainsSavesAndRemovesCrashResidue() throws {
    let profile = try DurationProfile()
    let history = DurationHistory(paths: profile.paths)
    let key = testDigest(0)
    for _ in 0..<400 { history.record(success: 7, for: key) }
    try history.clear()
    history.flush()
    #expect(history.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: profile.file.path))
    #expect(DurationHistory(paths: profile.paths).isEmpty)

    history.record(success: 12, for: key)
    history.flush()
    #expect(history.usualDuration(for: key) == nil)
    try FileManager.default.copyItem(at: profile.file, to: profile.staging)
    try history.clear()
    try history.clear()
    #expect(!FileManager.default.fileExists(atPath: profile.staging.path))
    #expect(!FileManager.default.fileExists(atPath: profile.file.path))
}

@Test @MainActor func durationHistoryRejectsDamagedAndOversizedFilesAndCanRelearn() throws {
    let profile = try DurationProfile()
    let key = testDigest(0)
    let valid = #"{"digest":"\#(key)","seconds":[1,2,3]}"#
    let invalid = ["broken", "[\(valid),\(valid)]", "[\(valid)]" + String(repeating: " ", count: 270_000),
                   #"[{"digest":"raw path","seconds":[1,2,3]}]"#,
                   #"[{"digest":"\#(key)","seconds":[0,2,3]}]"#,
                   #"[{"digest":"\#(key)","seconds":[1,2,3,4,5,6,7,8,9,10,11]}]"#]
    for text in invalid {
        try Data(text.utf8).write(to: profile.file)
        try #require(chmod(profile.file.path, 0o600) == 0)
        #expect(DurationHistory(paths: profile.paths).isEmpty)
    }
    let history = DurationHistory(paths: profile.paths)
    for _ in 0..<3 { history.record(success: 4, for: key) }
    history.flush()
    #expect(DurationHistory(paths: profile.paths).usualDuration(for: key) == 4)
}

@Test(arguments: ["symlink", "hardlink", "permissions", "directory"])
@MainActor func durationHistoryRefusesUnsafeReadSaveAndClear(_ unsafe: String) async throws {
    let profile = try DurationProfile()
    let history = DurationHistory(paths: profile.paths)
    let key = testDigest(0)
    for _ in 0..<3 { history.record(success: 3, for: key) }
    history.flush()
    let original = try Data(contentsOf: profile.file)
    let alias = profile.paths.directory.appendingPathComponent("unrelated")
    switch unsafe {
    case "symlink":
        try FileManager.default.moveItem(at: profile.file, to: alias)
        try FileManager.default.createSymbolicLink(at: profile.file, withDestinationURL: alias)
    case "hardlink":
        try FileManager.default.linkItem(at: profile.file, to: alias)
    case "permissions":
        try #require(chmod(profile.file.path, 0o644) == 0)
    default:
        try #require(chmod(profile.paths.directory.path, 0o755) == 0)
    }
    #expect(DurationHistory(paths: profile.paths).isEmpty)
    var failed = false
    history.onSaveError = { failed = true }
    history.record(success: 13, for: key)
    history.flush()
    for _ in 0..<50 where !failed { try await Task.sleep(for: .milliseconds(5)) }
    #expect(failed)
    #expect(throws: HubError.self) { try history.clear() }
    #expect(!history.isEmpty)
    let contents = try Data(contentsOf: profile.file)
    #expect(contents == original)
}
