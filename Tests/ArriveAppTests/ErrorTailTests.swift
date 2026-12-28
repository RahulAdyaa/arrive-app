import ArriveIPC
import Foundation
import Testing
@testable import Arrive

@Test(arguments: [true, false])
func expiredCapturesPrunedWhileIdle(onWake: Bool) async throws {
    let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-age-" + UUID().uuidString))
    let files = FileManager.default
    defer { try? files.removeItem(at: paths.directory) }
    let old = Date().addingTimeInterval(-90_000)

    func capture(age: Bool, mode: Int = 0o600) throws -> (id: String, url: URL) {
        let id = UUID().uuidString.lowercased()
        let url = paths.directory.appendingPathComponent("stderr-\(id).txt")
        try Data("test output".utf8).write(to: url)
        try files.setAttributes([.posixPermissions: mode, .modificationDate: age ? old : Date()],
                                ofItemAtPath: url.path)
        return (id, url)
    }
    func awaitRemoval(_ url: URL) async throws {
        for _ in 0..<100 {
            if !files.fileExists(atPath: url.path) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!files.fileExists(atPath: url.path))
    }

    let expired = try capture(age: true)
    let fresh = try capture(age: false)
    let unrelated = try capture(age: true, mode: 0o644)
    let link = paths.directory.appendingPathComponent("stderr-\(UUID().uuidString.lowercased()).txt")
    try files.createSymbolicLink(at: link, withDestinationURL: unrelated.url)
    // Enforce the read cutoff even before the first disk sweep.
    #expect(ErrorTail.read(id: expired.id, paths: paths) == nil)
    #expect(ErrorTail.read(id: fresh.id, paths: paths) == "test output")

    let cleanup = ErrorTailMaintenance(paths: paths, interval: onWake ? .seconds(3600) : .milliseconds(100))
    defer { withExtendedLifetime(cleanup) {} }
    try await awaitRemoval(expired.url)
    let later = try capture(age: true)
    if onWake { cleanup.didWake() }
    try await awaitRemoval(later.url)
    #expect(files.fileExists(atPath: fresh.url.path))
    #expect(files.fileExists(atPath: unrelated.url.path))
    #expect(files.fileExists(atPath: link.path))
}
