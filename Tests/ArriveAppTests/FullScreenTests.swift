import AppKit
import HubCore
import Testing
@testable import Arrive

/// Launches a separate disposable AppKit app. The app enters a real Space.
/// Mouse events are sent only to the test panel, never to the system cursor.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_FULLSCREEN"] == "1"))
@MainActor func fullScreenInAnotherProcess() async throws {
    _ = NSApplication.shared
    let workspace = NSWorkspace.shared
    let previous = workspace.frontmostApplication
    let folder = URL(fileURLWithPath: "/private/tmp/arrive-screen-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/FullScreenHost.swift")
    let binary = folder.appendingPathComponent("FullScreenHost")
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["swiftc", fixture.path, "-o", binary.path]
    try compiler.run()
    while compiler.isRunning { try await Task.sleep(for: .milliseconds(80)) }
    try #require(compiler.terminationStatus == 0)

    let defaults = try #require(UserDefaults(suiteName: "FullScreen-" + UUID().uuidString))
    let model = HubModel(defaults: defaults)
    let presenter = NotchPanelPresenter(model: model, trackMouse: false)
    let now = Date()
    try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                              title: "make", state: .running, startedAt: now, updatedAt: now))
    presenter.refresh(summary: Summary(model), visible: true)
    defer { presenter.refresh(summary: Summary(model), visible: false); model.stop() }
    let panel = try #require(NSApp.windows.first { $0.contentView is NotchHostingView && $0.isVisible })
    let host = try #require(panel.contentView as? NotchHostingView)
    func log(_ phase: String) throws -> Bool {
        let screen = try #require(panel.screen)
        let opts = NSApp.currentSystemPresentationOptions
        let flags = !opts.intersection([.hideMenuBar, .autoHideMenuBar, .fullScreen]).isEmpty
        let inset = screen.frame.maxY - screen.visibleFrame.maxY
        let hidden = NotchMenuVisibility.hiddenInFullScreen(on: screen)
        print("Screen check", phase, "flags", opts.rawValue, "system signal", flags,
              "top inset", inset, "safe", screen.safeAreaInsets.top, "geometry signal", inset <= screen.safeAreaInsets.top,
              "hidden in full screen", hidden)
        return hidden
    }
    let hiddenBefore = try log("before")
    let foreground = Process()
    foreground.executableURL = binary
    foreground.arguments = [folder.path]
    try foreground.run()
    defer {
        if foreground.isRunning { foreground.terminate() }
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(13))
    let entered = folder.appendingPathComponent("entered")
    while !FileManager.default.fileExists(atPath: entered.path) && foreground.isRunning && .now < deadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    try #require(FileManager.default.fileExists(atPath: entered.path))
    try await Task.sleep(for: .milliseconds(300))
    try #require(workspace.frontmostApplication?.processIdentifier == foreground.processIdentifier)
    // Run with automatic menu hiding in full screen and the pointer below
    // the menu bar. A physically revealed menu should allow routine events.
    let hidden = try log("in full screen")
    #expect(hidden, "The fixture should be in a full-screen Space with the menu bar hidden.")
    if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] {
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == foreground.processIdentifier {
            print("Fixture only", window[kCGWindowBounds as String] ?? "-", window[kCGWindowLayer as String] ?? "-")
        }
    }
    presenter.refresh(summary: Summary(model), visible: true)
    func move(x: CGFloat) throws {
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved,
            location: CGPoint(x: x, y: panel.frame.height - 10), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
        host.mouseMoved(with: event)
    }
    func typedCount() throws -> Int {
        let count = try String(contentsOf: folder.appendingPathComponent("typed"), encoding: .utf8)
        return try #require(Int(count))
    }
    let start = try typedCount()
    try move(x: 40)
    try await Task.sleep(for: .milliseconds(350))
    #expect(host.rootView.content.peek == nil)
    let beforePeek = try typedCount()
    #expect(beforePeek > start)
    try move(x: panel.frame.width / 2)
    try await Task.sleep(for: .milliseconds(450))
    #expect(host.rootView.content.peek?.rows.count == 1)
    #expect(!panel.isKeyWindow && workspace.frontmostApplication?.processIdentifier == foreground.processIdentifier)
    let open = try typedCount()
    #expect(open > beforePeek)
    try await Task.sleep(for: .milliseconds(250))
    let stillOpen = try typedCount()
    #expect(stillOpen > open)
    #expect(host.rootView.content.peek != nil)
    presenter.resetPeek()
    try await Task.sleep(for: .milliseconds(250))
    let closed = try typedCount()
    #expect(closed > stillOpen)
    #expect(host.rootView.content.peek == nil)
    print("Editor keystrokes at start, beside camera, opening, open, closed", start, beforePeek, open, stillOpen, closed)
    while foreground.isRunning && .now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    try #require(!foreground.isRunning)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("exited").path))
    for _ in 0..<20 where previous?.processIdentifier != workspace.frontmostApplication?.processIdentifier {
        try await Task.sleep(for: .milliseconds(100))
    }
    let hiddenAfter = try log("after")
    if previous?.processIdentifier == workspace.frontmostApplication?.processIdentifier {
        #expect(hiddenAfter == hiddenBefore)
    }
    print("Prior app restored", previous?.processIdentifier == workspace.frontmostApplication?.processIdentifier)
}

@Test @MainActor func routineStretchSuppressionIsDisplayAndMenuSpecific() {
    let display = CGRect(x: -1512, y: 140, width: 1512, height: 982)
    let full = CGRect(x: display.minX, y: display.minY + 33, width: 1512, height: 949)
    let menu = CGRect(x: display.minX, y: display.minY, width: 1512, height: 33)
    func window(_ bounds: CGRect, layer: NSWindow.Level = .normal, pid: pid_t = 17,
                opacity: Double = 1) -> [String: Any] {
        [kCGWindowBounds as String: bounds.dictionaryRepresentation,
         kCGWindowLayer as String: layer.rawValue,
         kCGWindowOwnerPID as String: pid, kCGWindowAlpha as String: opacity]
    }
    func hidden(_ windows: [[String: Any]]) -> Bool {
        NotchMenuVisibility.hiddenInFullScreen(display: display, safeTop: 32, frontPID: 17, windows: windows)
    }
    #expect(!hidden([]))
    #expect(!hidden([window(full.insetBy(dx: 0, dy: 22))]))
    #expect(!hidden([window(full, pid: 18)]))
    #expect(!hidden([window(full.offsetBy(dx: 1512, dy: 0))]))
    #expect(hidden([window(display)]))
    #expect(hidden([window(full)]))
    #expect(hidden([window(full), window(menu.offsetBy(dx: 1512, dy: 0), layer: .mainMenu)]))
    #expect(hidden([window(menu, layer: .mainMenu, opacity: 0), window(full)]))
    let showing = [window(full), window(menu, layer: .mainMenu)]
    #expect(!hidden(showing))
    let aboveMenu = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
    #expect(hidden(showing + [window(menu, layer: aboveMenu)]))
    #expect(!hidden(showing + [window(menu, layer: aboveMenu, opacity: 0)]))
    #expect(!hidden(showing + [window(menu.insetBy(dx: 720, dy: 0), layer: aboveMenu)]))
    #expect(!hidden(showing + [window(menu.offsetBy(dx: 1512, dy: 0), layer: aboveMenu)]))
    #expect(!hidden([window(menu, layer: .mainMenu), window(menu, layer: aboveMenu)]))
}

@Test func cameraBoundsWithFractionalEdgesOnOffsetDisplays() throws {
    for origin in [CGPoint.zero, CGPoint(x: -1512, y: 530), CGPoint(x: 120, y: -982)] {
        let display = CGRect(origin: origin, size: CGSize(width: 1512, height: 982))
        for width: CGFloat in [663.5, 664, 664.5, 665.25] {
            let left = CGRect(x: display.minX, y: display.maxY - 32, width: width, height: 32)
            let right = CGRect(x: display.maxX - width, y: left.minY, width: width, height: 32)
            let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
            #expect(placement.frame.minX == left.maxX)
            #expect(placement.frame.maxX == right.minX)
            #expect(placement.frame.midX == display.midX)
            #expect(placement.windowFrame.midX == display.midX)
            #expect(placement.windowFrame.maxY == display.maxY)
            #expect(!placement.acceptsHover(at: CGPoint(x: right.minX + 1, y: right.midY)))
        }
    }
}
