import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@Test func fixedWindowAccommodatesMaximumPeekAndSpring() throws {
    let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    for gap: CGFloat in [170, 185, 320] {
        let left = CGRect(x: 0, y: 950, width: (1512 - gap) / 2, height: 32)
        let right = left.offsetBy(dx: left.width + gap, dy: 0)
        let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
        #expect(placement.frame.size == CGSize(width: gap, height: 32))
        #expect(placement.platformWidth == max(470, gap + 200))
        #expect(placement.windowFrame.width > placement.platformWidth)
        #expect(placement.windowFrame.height > 32 + NotchPeek.maximumHeight)
        #expect(placement.windowFrame.midX == placement.frame.midX)
        let open = placement.path(at: .init(1, NotchPeek.maximumHeight)).boundingBoxOfPath
        #expect(open.size == CGSize(width: placement.platformWidth, height: 32 + NotchPeek.maximumHeight))
        #expect(open.midX + placement.windowFrame.minX == placement.frame.midX)
        #expect(placement.bodySize(at: .init(1, 134), stretch: 0).width == open.width - 24)
    }
}

/// Simulate losing the camera display with a peek open. Keep the real menu
/// item and running group alive through the transition and restore the host.
@Test @MainActor func waitGroupSurvivesNotchDisconnect() async throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
    let defaults = try #require(UserDefaults(suiteName: "NotchDisconnect-" + UUID().uuidString))
    let model = HubModel(defaults: defaults)
    let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
    let notch = NotchPanelPresenter(model: model, trackMouse: false)
    let menu = MenuBarPresenter()
    defer {
        notch.refresh(summary: Summary(model), visible: false, screens: [])
        NSStatusBar.system.removeStatusItem(menu.item)
        model.stop()
    }
    var alerts: [HubAlert] = []
    model.onAlert = { alerts.append($0) }
    let ids = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
    let start = Date()
    func send(_ index: Int, _ state: ActivityState) throws {
        try model.accept(Activity(source: "cli", id: ids[index], seq: state == .running ? 1 : 2,
                                  title: "make", state: state, startedAt: start, updatedAt: Date()))
    }
    func refresh(_ displays: [NSScreen]) {
        let summary = Summary(model)
        menu.refresh(summary, screens: displays)
        notch.refresh(summary: summary, visible: model.showNotch, screens: displays)
    }
    try send(0, .running)
    try send(1, .running)
    model.waitForSelection()
    let members = try #require(model.store.group?.members)
    refresh([screen])
    let window = try #require(NSApp.windows.first {
        !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
    })
    let host = try #require(window.contentView as? NotchHostingView)
    let compact = window.frame
    host.onPointer?(CGPoint(x: compact.midX, y: compact.maxY))
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while host.rootView.content.peek == nil && .now < deadline { try await Task.sleep(for: .milliseconds(16)) }
    #expect(host.rootView.content.peek?.group?.label == "0 of 2 ready")
    let otherDisplays = NSScreen.screens.filter { NotchPlacement(screen: $0) == nil }
    refresh(otherDisplays)
    #expect(!window.isVisible && host.rootView.content.peek == nil)
    try send(0, .succeeded)
    refresh(otherDisplays)
    #expect(!window.isVisible && alerts.isEmpty)
    #expect(menu.item.button?.accessibilityValue() as? String == "1 of 2 ready")
    #expect(menu.item.button?.title == "1/2")
    refresh([screen])
    #expect(menu.item.button?.title == "")
    try await Task.sleep(for: .milliseconds(300))
    #expect(window.isVisible && window.frame == compact && window.contentView === host)
    #expect(host.rootView.content.peek == nil)
    #expect(host.rootView.content.summary?.count == "1/2")
    #expect(model.store.group?.members == members)
    try send(1, .succeeded)
    refresh([screen])
    #expect(alerts == [.allReady(2)])
    #expect(menu.item.button?.accessibilityValue() as? String == "Both ready")
    #expect(menu.item.button?.title == "")
}

@Test @MainActor func notchRetainsOneButtonAndCurrentClickAnchor() async throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
    let suite = "NotchTests-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let model = HubModel(defaults: defaults)
    defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
    let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
    let presenter = NotchPanelPresenter()
    defer { presenter.refresh(summary: Summary(model), visible: false) }
    let id = UUID().uuidString.lowercased()
    let start = Date()
    func send(_ sequence: Int) throws {
        try model.accept(Activity(source: "cli", id: id, seq: sequence, title: "make",
                                  state: .running, progress: Double(sequence) / 100,
                                  startedAt: start, updatedAt: Date()))
    }
    try send(1)
    presenter.refresh(summary: Summary(model), visible: true)
    let window = try #require(NSApp.windows.first {
        !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
    })
    let host = try #require(window.contentView as? NotchHostingView)
    let press = host.rootView.onPress
    var anchor: CGRect?
    var display: NSScreen?
    presenter.onClick = { anchor = $0; display = $1 }

    let placement = try #require(NotchPlacement(screen: screen))
    for sequence in 2...100 {
        try send(sequence)
        presenter.refresh(summary: Summary(model), visible: true)
        #expect(window.contentView === host)
        #expect(host.rootView.content.summary == Summary(model))
        #expect(window.frame == placement.windowFrame)
        #expect(window.ignoresMouseEvents)
    }
    host.layoutSubtreeIfNeeded()
    for x in stride(from: 0, to: host.bounds.width, by: 1) {
        #expect(host.hitTest(CGPoint(x: x, y: host.bounds.midY)) == nil)
    }
    press()
    #expect(anchor == placement.frame)
    #expect(display == screen)
    presenter.refresh(summary: Summary(model), visible: false)
    #expect(!window.isVisible)
}
