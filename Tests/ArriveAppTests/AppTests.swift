import Testing
import Foundation
import AppKit
import SwiftUI
import ArriveIPC
import HubCore
@testable import Arrive

@Test func notchGeometryAndExternalFallback() throws {
    for x: CGFloat in [-1512, 0, 1512] {
        let display = NSRect(x: x, y: 240, width: 1512, height: 982)
        let left = NSRect(x: x, y: 1190, width: 665, height: 32)
        let right = NSRect(x: x + 847, y: 1190, width: 665, height: 32)
        let p = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
        #expect(p.frame.width == 182)
        #expect(p.frame.maxY == display.maxY)
        #expect(p.frame.height == 32)
        #expect(p.frame.minX == left.maxX)
        #expect(p.frame.maxX == right.minX)
        #expect(p.platformWidth == 470 && p.windowFrame.width > p.platformWidth)
        #expect(NotchPlacement(display: display, safeTop: 0, left: nil, right: nil) == nil)
        for anchor in [p.frame, right, NSRect(x: display.maxX - 15, y: 1190, width: 15, height: 32)] {
            let details = NotchPlacement.panelFrame(size: CGSize(width: 368, height: 420), anchor: anchor, display: display)
            #expect(display.contains(details))
            #expect(details.maxY < anchor.minY)
        }
    }
}

private func sample(_ title: String, replacing job: Activity? = nil, state: ActivityState = .running) -> Activity {
    let now = Date()
    return Activity(source: "cli", id: job?.id ?? UUID().uuidString.lowercased(), seq: job == nil ? 1 : 2,
                    title: title, state: state, startedAt: job?.startedAt ?? now, updatedAt: now)
}

@MainActor
private func makeModel(clock: @escaping () -> TimeInterval = { HubModel.uptime }) -> HubModel {
    let isolated = UserDefaults(suiteName: "ArriveTests-" + UUID().uuidString)!
    return HubModel(defaults: isolated, clock: clock)
}

@Test @MainActor func repeatedGroupsAfterDismissal() throws {
    let model = makeModel()
    defer { model.stop() }
    var events = [HubAlert]()
    model.onAlert = { events.append($0) }
    for _ in 0..<2 {
        let first = sample("make"), second = sample("npm")
        try model.accept(first)
        try model.accept(second)
        model.toggleJob(first.key)
        model.waitForSelection()
        #expect(model.store.group == nil)
        model.toggleJob(first.key)
        model.waitForSelection()
        #expect(model.store.group?.members == [first.key, second.key])
        try model.accept(sample("npm", replacing: second, state: .succeeded))
        #expect(Summary(model).label == "1 of 2 ready")
        let result = sample("make", replacing: first, state: .succeeded)
        try model.accept(result)
        try model.accept(result)
        #expect(Summary(model).label == "Both ready")
        model.dismissGroup()
        model.dismiss(model.clearable)
        #expect(model.visible.isEmpty)
        #expect(!model.showNotch)
    }
    #expect(events == [.allReady(2), .allReady(2)])
}

@Test @MainActor func errorTailRejectsLinksAndUnsafeFiles() throws {
    let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-peek-" + UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: paths.directory) }
    let key = UUID().uuidString.lowercased()
    let file = paths.directory.appendingPathComponent("stderr-\(key).txt")
    try Data("some text".utf8).write(to: file)
    try #require(chmod(file.path, 0o644) == 0)
    #expect(ErrorTail.read(id: key, paths: paths) == nil)
    try #require(chmod(file.path, 0o600) == 0)
    #expect(ErrorTail.read(id: key, paths: paths) == "some text")
    let alias = UUID().uuidString.lowercased()
    let link = paths.directory.appendingPathComponent("stderr-\(alias).txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    #expect(ErrorTail.read(id: alias, paths: paths) == nil)
    ErrorTail.remove(id: key, paths: paths)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test @MainActor func twoRealCommandsThroughReceiver() async throws {
    try await exercisePair(demo: false)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_DEMO"] == "1"))
@MainActor func tryTwoJobsThroughReceiver() async throws {
    try await exercisePair(demo: true)
}

@MainActor private func exercisePair(demo: Bool) async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let binary = root.appendingPathComponent(".build/debug/arrivectl")
    let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-demo-" + UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: paths.directory) }
    let model = makeModel()
    var alerts = [HubAlert]()
    model.onAlert = { alerts.append($0) }
    let server = HubServer(paths: paths) { job in
        try DispatchQueue.main.sync { try model.accept(job) }
    }
    try server.start()
    defer {
        model.stop()
        server.stop()
        #expect(DurationHistory(paths: paths).isEmpty == demo)
    }
    model.cliURL = binary
    model.paths = paths
    if demo { model.tryTwoJobs() }
    let processes = try (demo ? [] : ["/bin/sh", "/bin/sleep"]).map { command in
        let p = Process()
        p.executableURL = binary
        p.arguments = ["run", command] + (command == "/bin/sleep" ? ["2.5"] : ["-c", "sleep 1.5"])
        p.environment = ["ARRIVE_HOME": paths.directory.path, "PATH": "/usr/bin:/bin"]
        try p.run()
        return p
    }
    for _ in 0..<140 where model.active.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
    try #require(model.active.count == 2)
    #expect(Set(model.visible.map(\.activity.title)) == ["sleep", "sh"])
    model.waitForSelection()
    #expect(model.showNotch)
    let deadline = ContinuousClock.now.advanced(by: .seconds(demo ? 25 : 5))
    while model.active.count == 2 && .now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    #expect(model.store.group?.readyCount == 1)
    #expect(model.visible.first { $0.activity.state == .succeeded }?.activity.title == (demo ? "sleep" : "sh"))
    #expect(alerts.isEmpty)
    while (!model.active.isEmpty || processes.contains(where: \.isRunning)) && .now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(processes.allSatisfy { !$0.isRunning && $0.terminationStatus == 0 })
    #expect(model.store.group?.isReady == true)
    #expect(alerts == [.allReady(2)])
}

@Test @MainActor func panelLayout() throws {
    _ = NSApplication.shared
    let model = makeModel()
    defer { model.stop() }
    let first = sample("make")
    for phase in ["empty", "jobs", "waiting", "failed", "short", "small"] {
        if phase == "jobs" {
            try model.accept(first)
            try model.accept(sample("npm"))
        }
        if phase == "waiting" { model.waitForSelection() }
        if phase == "failed" { try model.accept(sample("make", replacing: first, state: .failed)) }
        if phase == "short" {
            for _ in 0..<8 { try model.accept(sample("npm")) }
            model.showNotice("Test sent to macOS. Focus may silence the banner.")
        }
        let limit = switch phase {
        case "short": CGSize(width: 368, height: 350)
        case "small": CGSize(width: 304, height: 260)
        default: CGSize(width: 368, height: 600)
        }
        let panel = NSHostingView(rootView: ActivityPanel(model: model, limit: limit, close: {}))
        let size = panel.fittingSize
        #expect(size.width == min(NotchPlacement.menuWidth, limit.width))
        #expect(size.height >= 125 && size.height <= limit.height)
        if phase == "small" { #expect(size.height == limit.height) }
        if let folder = ProcessInfo.processInfo.environment["ARRIVE_TEST_RENDERS"] {
            panel.frame = CGRect(origin: .zero, size: size)
            panel.layoutSubtreeIfNeeded()
            let bitmap = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
            panel.cacheDisplay(in: panel.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(phase + ".png"))
        }
    }
}

@Test @MainActor func currentDisplayPlacementAndResizing() async throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.screens.first else { return }
    let model = makeModel()
    let details = DetailsPresenter(model: model)
    let notch = NotchPanelPresenter()
    defer { details.close(); model.stop() }

    let placement = NotchPlacement(screen: screen)
    if screen.safeAreaInsets.top > 0, screen.auxiliaryTopLeftArea != nil, screen.auxiliaryTopRightArea != nil {
        try #require(placement != nil)
    }
    let anchor = placement?.frame ?? NSRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 40, height: 24)
    details.show(anchor: anchor, screen: screen)
    try await Task.sleep(for: .milliseconds(450))
    let window = try #require(NSApp.windows.first { $0.title == "Arrive" && $0.isVisible })
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while window.alphaValue < 1 && .now < deadline { try await Task.sleep(for: .milliseconds(16)) }
    let emptySize = window.frame.size
    #expect(emptySize.width == 360)
    #expect(abs(window.frame.midX - anchor.midX) <= 0.5)
    #expect(window.frame.maxY == floor(min(screen.visibleFrame.maxY, anchor.minY)) - 6)
    #expect(emptySize.height >= 125 && emptySize.height < 200)
    #expect(window.frame.maxY <= anchor.minY)
    #expect(window.styleMask.contains(.nonactivatingPanel))
    #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
    let first = sample("make"), second = sample("make")
    try model.accept(first)
    try model.accept(second)
    notch.refresh(summary: Summary(model), visible: true)
    defer { notch.refresh(summary: Summary(model), visible: false) }
    try await Task.sleep(for: .milliseconds(400))
    // On a busy Mac, drawing can take a second longer.
    let resized = ContinuousClock.now.advanced(by: .seconds(3))
    while window.frame.height == emptySize.height && .now < resized { try await Task.sleep(for: .milliseconds(16)) }
    let twoSize = window.frame.size
    #expect(twoSize.height != emptySize.height)
    if let placement {
        // AppKit snaps the x origin to a whole point on a Retina display.
        let compact = try #require(NSApp.windows.first {
            $0.isVisible && $0.frame == placement.windowFrame &&
            $0.frame.maxY == screen.frame.maxY
        })
        #expect(compact.collectionBehavior.contains(.canJoinAllSpaces))
        print("Arrive notch frame", compact.frame, "camera", placement.frame)
    }
    func command(_ character: String, _ code: UInt16) throws -> Bool {
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: code))
        return window.performKeyEquivalent(with: key)
    }
    #expect(try command("\r", 36))
    #expect(model.store.group?.members == [first.key, second.key])
    try model.accept(sample("make", replacing: first, state: .succeeded))
    try await Task.sleep(for: .milliseconds(440))
    #expect(window.frame.size != twoSize)
    #expect(screen.frame.contains(window.frame))
    #expect(Summary(model).label == "1 of 2 ready")
    print("Arrive panel heights", emptySize.height, twoSize.height, window.frame.height)
    #expect(try command("w", 13))
    #expect(!details.isVisible)
    #expect(model.store.group?.readyCount == 1)
}

@Test func smallAndOffsetScreenBounds() {
    for width: CGFloat in [320, 732] {
        let visible = CGRect(x: -width, y: -420, width: width, height: 420)
        for x in [visible.minX - 30, visible.midX, visible.maxX] {
            let anchor = CGRect(x: x, y: 5, width: 30, height: 24)
            let frame = NotchPlacement.panelFrame(size: CGSize(width: 368, height: 524),
                                                   anchor: anchor, display: visible)
            #expect(visible.contains(frame))
            #expect(frame.minX >= visible.minX + 8)
            #expect(frame.maxX <= visible.maxX - 8)
            #expect(frame.width == min(368, width - 16))
            #expect(frame.minY == visible.minY + 8)
            #expect(frame.maxY == visible.maxY - 6)
        }
        #expect(NotchPlacement(display: visible, safeTop: 32,
            left: CGRect(x: 0, y: 0, width: 665, height: 32),
            right: CGRect(x: 847, y: 0, width: 665, height: 32)) == nil)
    }
}

@Test @MainActor func duplicateTitlesAndPanelCommands() throws {
    let model = makeModel()
    defer { model.stop() }
    let first = sample("npm"), second = sample("npm"), third = sample("make")
    try model.accept(first)
    #expect(model.runNumber(first) == nil)
    #expect(!model.handlePanelCommand("\r"))
    try model.accept(second)
    try model.accept(third)
    #expect(model.displayName(first) == "npm, run 1")
    #expect(model.displayName(second) == "npm, run 2")
    #expect(model.displayName(third) == "make")
    model.toggleJob(second.key)
    #expect(model.handlePanelCommand("\u{3}"))
    #expect(model.store.group?.members == [first.key, third.key])
    #expect(!model.handlePanelCommand("\r"))
    try model.accept(sample("npm", replacing: first, state: .succeeded))
    #expect(!model.handlePanelCommand("k"))
    #expect(model.handlePanelCommand("d"))
    #expect(model.handlePanelCommand("k"))
    #expect(model.active == [second.key, third.key])
    #expect(model.visible.count == 2)
    #expect(model.displayName(second) == "npm, run 2")
    #expect(!model.handlePanelCommand("d"))
}

@Test @MainActor func awakeDeadlineAndCompletionVisibility() throws {
    var awake: TimeInterval = 10
    let model = makeModel(clock: { awake })
    defer { model.stop() }
    var alerts = [HubAlert]()
    model.onAlert = { alerts.append($0) }
    let old = Date().addingTimeInterval(-3600)
    let first = Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                         title: "build", state: .running, startedAt: old, updatedAt: old)
    let other = sample("make")
    try model.accept(first)
    try model.accept(other)
    model.waitForSelection()
    try model.accept(sample("make", replacing: other, state: .succeeded))
    awake = 39.9
    model.tick()
    #expect(model.store.group?.hasLost == false)
    awake = 40
    model.tick()
    let lost = try #require(model.store.group)
    #expect(lost.hasLost)
    let incomplete = HubAlert.groupIncomplete(lost, failedJob: nil)
    #expect(alerts == [incomplete])
    let content = model.notificationContent(for: incomplete)
    #expect(content.body == "1 of 2 ready, 1 lost")
    #expect(content.sound == nil)
    awake = 49
    model.tick()
    #expect(model.showNotch)
    try model.accept(sample("build", replacing: first, state: .succeeded))
    #expect(model.showNotch)
    #expect(alerts == [incomplete, .allReady(2)])
    awake = 56
    model.tick()
    #expect(!model.showNotch)
    #expect(model.store.group?.isReady == true)
}

@Test @MainActor func notificationProbeRequiresOptIn() {
    let model = makeModel()
    defer { model.stop() }
    #expect(!model.notificationsOn)
    model.testNotification()
    #expect(!model.notificationsOn)
    #expect(model.notice == "Turn on notifications first.")
}

@Test @MainActor func menuBarFallbackAndAccessibility() throws {
    _ = NSApplication.shared
    guard !NSScreen.screens.isEmpty else { return }
    let menu = MenuBarPresenter()
    defer { NSStatusBar.system.removeStatusItem(menu.item) }
    let model = makeModel()
    defer { model.stop() }
    let button = try #require(menu.item.button)
    menu.refresh(Summary(model), screens: [])
    #expect(button.accessibilityLabel() == "Arrive")
    #expect(button.accessibilityValue() as? String == "No jobs running")
    let first = sample("make")
    try model.accept(first)
    try model.accept(sample("npm"))
    model.waitForSelection()
    try model.accept(sample("make", replacing: first, state: .succeeded))
    menu.refresh(Summary(model), screens: [])
    #expect(button.title == "1/2")
    #expect(button.accessibilityValue() as? String == "1 of 2 ready")
    #expect(button.cell?.usesSingleLineMode == true)
    if let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) {
        menu.refresh(Summary(model), screens: [screen])
        #expect(button.title.isEmpty)
        #expect(button.accessibilityValue() as? String == "1 of 2 ready")
        #expect(button.toolTip?.contains("1 of 2 ready") == true)
        menu.refresh(Summary(model), notchEnabled: false, screens: [screen])
        #expect(button.title == "1/2")
    }
    menu.item.isVisible = false
    let (anchor, screen) = try #require(menu.location)
    let frame = NotchPlacement.panelFrame(size: CGSize(width: 368, height: 279),
                                          anchor: anchor, display: screen.visibleFrame)
    #expect(screen.visibleFrame.contains(frame))
    #expect(frame.width > 0 && frame.height > 0)
}

@Test(arguments: [ActivityState.cancelled, .failed])
@MainActor func lastOutcomeMatchesNotification(outcome: ActivityState) throws {
    let model = makeModel()
    defer { model.stop() }
    let first = sample("make"), second = sample("npm")
    var alerts: [HubAlert] = []
    model.onAlert = { alerts.append($0) }
    try model.accept(first)
    try model.accept(second)
    model.waitForSelection()
    try model.accept(sample("make", replacing: first, state: .succeeded))
    let terminal = sample("npm", replacing: second, state: outcome)
    try model.accept(terminal)
    try model.accept(terminal)
    let alert = try #require(alerts.first)
    #expect(alerts.count == 1)
    let notification = model.notificationContent(for: alert)
    if outcome == .cancelled {
        #expect(notification.title == "Group incomplete")
        #expect(notification.body == "1 of 2 ready, 1 cancelled")
        #expect(notification.sound == nil)
    } else {
        #expect(notification.title == "npm failed")
        #expect(notification.body == "1 of 2 ready, 1 failed")
        #expect(notification.sound != nil)
    }
}

@Test @MainActor func visibleRunNumbersResetOnlyAfterLastRowLeaves() throws {
    let model = makeModel()
    defer { model.stop() }
    let first = sample("make"), second = sample("make")
    try model.accept(first)
    try model.accept(second)
    try model.accept(sample("make", replacing: first, state: .succeeded))
    model.dismiss([first.key, first.key])
    #expect(model.runNumber(first) == nil)
    #expect(model.runNumber(second) == 2)
    let renamed = sample("new", replacing: second)
    try model.accept(renamed)
    #expect(model.visible.map(\.activity) == [renamed])
    let next = sample("make", state: .failed)
    try model.accept(next)
    #expect(model.displayName(next) == "make")
    let last = sample("make", state: .succeeded)
    try model.accept(last)
    #expect(model.runNumber(next) == 1 && model.runNumber(last) == 2)
    model.dismiss(model.clearable)
    try model.accept(next)
    let fresh = sample("make")
    try model.accept(fresh)
    #expect(model.runNumber(fresh) == nil)
    #expect(model.visible.count == 2)
}

@Test @MainActor func dismissedReconnectCannotReviveTheNotch() throws {
    var awake: TimeInterval = 0
    let model = makeModel(clock: { awake })
    defer { model.stop() }
    let hidden = sample("make")
    try model.accept(hidden)
    awake = 30
    model.tick()
    model.dismiss([hidden.key])
    let done = sample("npm", state: .succeeded)
    try model.accept(done)
    var refreshes = 0
    model.onChange = { refreshes += 1 }
    awake = 33
    try model.accept(sample("make", replacing: hidden))
    #expect(model.store.hasLiveJobs)
    #expect(model.active.isEmpty && model.visible.count == 1)
    #expect(refreshes == 0)
    awake = 37
    model.tick()
    #expect(refreshes == 1 && !model.showNotch)
    awake = 42
    try model.accept(Activity(source: "cli", id: hidden.id, seq: 3, title: "make", state: .running,
                              startedAt: hidden.startedAt, updatedAt: Date()))
    #expect(!model.showNotch)
    awake = 72
    model.tick()
    #expect(!model.store.hasLiveJobs && !model.showNotch)
    #expect(refreshes == 1)
}
