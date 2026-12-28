import AppKit
import HubCore
import Testing
@testable import Arrive

@Test func hoverIncludesFourClearPointsButExcludesBothMenus() throws {
    let display = NSRect(x: 0, y: 0, width: 1512, height: 982)
    let left = NSRect(x: 0, y: 950, width: 665, height: 32)
    let right = NSRect(x: 847, y: 950, width: 665, height: 32)
    let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
    for x: CGFloat in [650, 664, 847, 860] {
        #expect(!placement.acceptsHover(at: CGPoint(x: x, y: 966)))
    }
    for y: CGFloat in [946, 949, 966, 982] {
        #expect(placement.acceptsHover(at: CGPoint(x: 756, y: y)))
    }
    #expect(!placement.acceptsHover(at: CGPoint(x: 756, y: 983)))
    #expect(!placement.acceptsHover(at: CGPoint(x: 756, y: 945)))
    let shortLeft = CGRect(x: 635, y: 950, width: 30, height: 32)
    let crowded = try #require(NotchPlacement(display: display, safeTop: 32, left: shortLeft, right: right))
    #expect(crowded.frame == placement.frame)
}

/// Route synthetic AppKit events only to a separate test window, without
/// moving the user's actual cursor, requesting permissions or sending keys.
@Test @MainActor func hoverAndClickThroughNativeHost() async throws {
    _ = NSApplication.shared
    guard NSScreen.screens.contains(where: { NotchPlacement(screen: $0) != nil }) else { return }
    let defaults = try #require(UserDefaults(suiteName: "Pointer-" + UUID().uuidString))
    let model = HubModel(defaults: defaults)
    let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
    var reduced = false
    let presenter = NotchPanelPresenter(model: model, reduceMotion: { reduced }, trackMouse: false)
    var clicks = 0
    presenter.onClick = { _, _ in clicks += 1 }
    model.onChange = { presenter.refresh(summary: Summary(model), visible: model.showNotch) }
    var messages: [HubAlert] = []
    // Exercise outcomes here. Producer start events have separate coverage.
    model.onAlert = { alert in
        messages.append(alert)
        presenter.enqueue(NotchEvent(alert, model: model))
    }
    defer {
        model.onChange = nil
        model.onAlert = nil
        presenter.resetPeek()
        presenter.refresh(summary: Summary(model), visible: false)
        model.stop()
    }
    let started = Date()
    let ids = (0..<5).map { _ in UUID().uuidString.lowercased() }
    func send(_ index: Int, _ state: ActivityState = .running) throws {
        try model.accept(Activity(source: "cli", id: ids[index], seq: state == .running ? 1 : 2,
                                  title: "task", state: state, startedAt: started, updatedAt: Date()))
    }
    try send(0)
    try send(1)
    let window = try #require(NSApp.windows.first {
        $0.contentView is NotchHostingView && !prior.contains(ObjectIdentifier($0))
    })
    let host = try #require(window.contentView as? NotchHostingView)
    let content = host.rootView.content
    // The initial model changes are delivered together on the next frame.
    let mounted = ContinuousClock.now.advanced(by: .seconds(2))
    while content.placement == nil && .now < mounted {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(window.isVisible && content.placement != nil)
    let compact = window.frame
    let front = NSWorkspace.shared.frontmostApplication
    try await Task.sleep(for: .milliseconds(150))
    #expect(!window.canBecomeKey && !window.canBecomeMain && !window.isKeyWindow)
    #expect(window.ignoresMouseEvents)
    let camera = try #require(content.placement).frame
    let cameraY = compact.height - camera.height / 2

    func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1))
    }
    func move(_ x: CGFloat, _ y: CGFloat) throws {
        host.mouseMoved(with: try event(.mouseMoved, CGPoint(x: x, y: y)))
    }
    func click(_ p: CGPoint) throws {
        window.sendEvent(try event(.leftMouseDown, p))
        window.sendEvent(try event(.leftMouseUp, p))
    }
    let wing = CGPoint(x: camera.maxX - compact.minX + 25, y: cameraY)
    func waitForStretch(_ kind: NotchEvent.Kind, segments: [Bool]) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while .now < deadline {
            if presenter.currentEvent?.kind == kind && abs(host.presentedProgress - 1) < 0.0001 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let message = try #require(presenter.currentEvent)
        try #require(message.kind == kind)
        #expect(message.segments == segments)
        #expect(content.peek == nil && !window.ignoresMouseEvents)
        #expect(window.frame == compact && !window.isKeyWindow)
        let strip = try #require(host.presentedPath).boundingBoxOfPath
        #expect(abs(strip.height - camera.height - 52) < 0.02)
        #expect(abs(strip.width - camera.width - 112) < 0.02)
        #expect(abs(strip.midX + compact.minX - camera.midX) < 0.01)
        #expect(host.hitTest(wing) != nil)
        #expect(host.hitTest(CGPoint(x: compact.width / 2, y: compact.height - camera.height - 26)) != nil)
        #expect(host.hitTest(CGPoint(x: wing.x, y: compact.height - camera.height - 58)) == nil)
    }
    try move(40, cameraY)
    try await Task.sleep(for: .milliseconds(210))
    #expect(content.peek == nil)
    try move(compact.width / 2, cameraY)
    try await Task.sleep(for: .milliseconds(40))
    try move(-2, 0)
    try await Task.sleep(for: .milliseconds(170))
    #expect(content.peek == nil)
    try move(compact.width / 2, compact.height)
    try await Task.sleep(for: .milliseconds(550))
    #expect(content.peek?.waitTitle == "Wait for Both")
    #expect(window.frame.width == compact.width && window.frame.maxY == compact.maxY)
    let afterHover = NSWorkspace.shared.frontmostApplication
    #expect(!window.isKeyWindow && afterHover?.processIdentifier == front?.processIdentifier,
            "Front app before hover was \(front?.localizedName ?? "unknown"), after hover \(afterHover?.localizedName ?? "unknown")")
    #expect(host.hitTest(CGPoint(x: -1, y: window.frame.height - 12)) == nil)
    #expect(!window.ignoresMouseEvents)
    let list = try #require(content.peek)
    // The wait pill and the group alert toggle occupy the same spot
    // in the right card. Actual panel clicks must not fall through to details.
    let pill = CGPoint(x: compact.width / 2 + 120, y: compact.height - camera.height - list.height + 30)
    try #require(host.hitTest(pill) != nil)
    try click(pill)
    func waitForAlertState(_ enabled: Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while content.peek?.group?.alertsOn != enabled && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(content.peek?.group?.alertsOn == enabled)
        // The snapshot can change before SwiftUI replaces Wait for Both
        // with the alert toggle at the same point. Draw before the next click.
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(model.groupAlertsOn == enabled)
        #expect(model.store.group?.members.count == 2)
        #expect(content.peek?.height == list.height)
        #expect(clicks == 0 && !window.isKeyWindow && window.frame == compact)
    }
    try await waitForAlertState(true)
    let members = try #require(model.store.group?.members)
    for enabled in [false, true] {
        try click(pill)
        try await waitForAlertState(enabled)
        #expect(model.store.group?.members == members)
    }
    try send(0, .cancelled)
    try send(1, .succeeded)
    try send(1, .succeeded)
    #expect(messages.count == 1)
    // A group completion must not replace the live rows under the pointer.
    #expect(content.peek != nil && presenter.currentEvent == nil)
    try move(-2, 0)
    try await waitForStretch(.stopped, segments: [true, false])
    // A pointer over the wing must count as a hover even outside the camera.
    let entered = ContinuousClock.now
    try move(wing.x, wing.y)
    let opened = entered.advanced(by: .seconds(2))
    while content.peek == nil && .now < opened {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(ContinuousClock.now - entered >= .milliseconds(100))
    #expect(presenter.currentEvent == nil)
    #expect(content.peek?.rows.count == 2)
    #expect(content.peek?.group?.ready == 1)
    #expect(!window.isKeyWindow)
    presenter.resetPeek()
    model.dismissGroup()
    try send(2)
    try send(3)
    try send(4)
    reduced = true
    try move(compact.width / 2, cameraY)
    // Observe the first rendered reduced-motion mask, not a fixed offset
    // from the pointer event (which also includes the hover dwell).
    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
    let reducedHeight = camera.height + NotchPeek(model: model).height
    var heights = Set<CGFloat>()
    repeat {
        try await Task.sleep(for: .milliseconds(5))
        let height = (host.presentedPath?.boundingBoxOfPath.height ?? 0)
        if content.isOpen && height != camera.height { heights.insert(height) }
    } while !content.settled && .now < deadline
    #expect(content.settled)
    #expect(heights == [reducedHeight])
    #expect((host.presentedPath?.boundingBoxOfPath.height ?? 0) == reducedHeight)
    #expect(content.reduceMotion && content.peek?.rows.count == 3 && content.peek?.more == 2)
    try move(-1, 0)
    try await Task.sleep(for: .milliseconds(100))
    try move(compact.width / 2, cameraY)
    try await Task.sleep(for: .milliseconds(280))
    #expect(content.peek != nil)
    let job = CGPoint(x: compact.width / 2 - 112, y: compact.height - camera.height - 22)
    try #require(host.hitTest(job) != nil)
    try click(job)
    try await Task.sleep(for: .milliseconds(100))
    #expect(clicks == 1)
    #expect(content.peek == nil && window.frame == compact)
    model.waitForSelection()
    for index in 2...4 { try send(index, .succeeded) }
    try send(4, .succeeded)
    #expect(messages.count == 2)
    try await waitForStretch(.ready, segments: [true, true, true])
    // With Reduce Motion on, the whole event fades in at its final size. Clicking
    // the visible text invokes the details handoff, then restores pass-through.
    let width = try #require(host.presentedPath).boundingBoxOfPath.width
    try await Task.sleep(for: .milliseconds(240))
    #expect(host.presentedPath?.boundingBoxOfPath.width == width)
    try click(wing)
    #expect(clicks == 2)
    #expect(presenter.currentEvent == nil && window.ignoresMouseEvents)
    #expect(host.hitTest(wing) == nil)
    #expect(window.frame == compact && !window.isKeyWindow)
    try move(compact.width / 2, cameraY)
    try await Task.sleep(for: .milliseconds(360))
    #expect(content.peek != nil)
    try move(-1, 0)
    try await Task.sleep(for: .milliseconds(490))
    #expect(!content.isOpen && window.ignoresMouseEvents && window.frame == compact)
}
