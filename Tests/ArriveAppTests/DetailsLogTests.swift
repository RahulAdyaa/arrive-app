import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

@MainActor
struct DetailsLogTests {
    private let id = UUID().uuidString.lowercased()
    private let model = HubModel(defaults: UserDefaults(suiteName: "DetailsLog-" + UUID().uuidString)!)

    private func capture() throws -> URL {
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-log-" + id))
        model.paths = paths
        let url = paths.directory.appendingPathComponent("stderr-\(id).txt")
        try Data("captured test output".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    private func cleanUp() {
        model.stop()
        if let paths = model.paths { try? FileManager.default.removeItem(at: paths.directory) }
    }

    private func add(_ source: String, state: ActivityState = .failed, seq: Int = 1) throws -> ActivityKey {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let job = Activity(source: source, id: id, seq: seq, title: source, state: state,
                           startedAt: start, updatedAt: start.addingTimeInterval(Double(seq)))
        try model.accept(job)
        return job.key
    }

    @Test func availabilityAndClickApplyTheSameCaptureLimits() throws {
        defer { cleanUp() }
        let file = try capture()
        let key = try add("cli")
        let files = FileManager.default
        for size in [0, 16384, 16385] {
            try Data(repeating: 65, count: size).write(to: file)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            #expect(ErrorTail.isAvailable(id: id, paths: model.paths) == (size == 16384))
            #expect((CapturedLog(key: key, model: model) != nil) == (size == 16384))
        }

        _ = try capture()
        #expect(ErrorTail.isAvailable(id: id, paths: model.paths))
        let expired = Date(timeIntervalSinceNow: -90000)
        try files.setAttributes([.modificationDate: expired], ofItemAtPath: file.path)
        #expect(!ErrorTail.isAvailable(id: id, paths: model.paths))
        #expect(CapturedLog(key: key, model: model) == nil)

        _ = try capture()
        let target = file.deletingLastPathComponent().appendingPathComponent("other.txt")
        try files.moveItem(at: file, to: target)
        try files.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(!ErrorTail.isAvailable(id: id, paths: model.paths))
        #expect(CapturedLog(key: key, model: model) == nil)
    }

    @Test func captureRequiresAVisibleFailedWrappedJob() throws {
        defer { cleanUp() }
        _ = try capture()
        // A source reusing the same UUID cannot open the wrapped job's file.
        for source in ["cli.zsh", "example"] {
            let key = try add(source)
            #expect(CapturedLog(key: key, model: model) == nil)
        }
        let key = try add("cli", state: .running)
        #expect(CapturedLog(key: key, model: model) == nil)
        _ = try add("cli", seq: 2)
        let log = try #require(CapturedLog(key: key, model: model))
        #expect(log.title == "cli")
        #expect(log.text == "captured test output")
        model.dismiss([key])
        _ = try capture()
        #expect(CapturedLog(key: key, model: model) == nil)
    }

    @Test func logReopensAsOrdinaryDetailsAndRechecksTheFileOnClick() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { return }
        let details = DetailsPresenter(model: model)
        defer { details.close(animated: false); cleanUp() }
        let anchor = CGRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 20, height: 24)
        let url = try capture()
        let key = try add("cli")
        details.show(anchor: anchor, screen: screen, logKey: key)
        #expect(details.isVisible && details.showingLog)
        details.close()
        details.show(anchor: anchor, screen: screen)
        #expect(details.isVisible && !details.showingLog)
        details.show(anchor: anchor, screen: screen, logKey: key)
        details.close(animated: false)
        #expect(!details.showingLog)
        try FileManager.default.removeItem(at: url)
        details.show(anchor: anchor, screen: screen, logKey: key)
        #expect(details.isVisible && !details.showingLog)
        #expect(model.notice == "This error log is no longer available.")
    }
}
