import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor
struct PanelMotionTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "Panel-" + UUID().uuidString)!)

    @discardableResult
    private func send(_ title: String, duration: Double, previous: Activity? = nil,
                      outcome: ActivityState = .succeeded) throws -> Activity {
        let start = previous?.startedAt ?? Date().addingTimeInterval(-duration)
        let job = Activity(source: "cli", id: previous?.id ?? UUID().uuidString.lowercased(),
                           seq: previous == nil ? 1 : 2, title: title,
                           state: previous == nil ? .running : outcome, startedAt: start,
                           updatedAt: start.addingTimeInterval(duration))
        try model.accept(job)
        return job
    }

    @Test func panelAppearanceAndBounds() throws {
        _ = NSApplication.shared
        defer { model.stop() }
        var normalHeight: CGFloat = 0
        func render(_ name: String, width: CGFloat = 360, dark: Bool = false, opaque: Bool = false,
                    contrast: Bool = false, large: Bool = false, purple: Bool = false) throws {
            let size = CGSize(width: width, height: 480)
            let content = ActivityPanel(model: model, limit: size, close: {}, solid: opaque,
                                        increasedContrast: contrast)
                .environment(\.colorScheme, dark ? .dark : .light)
                .dynamicTypeSize(large ? .accessibility2 : .large)
                .accentColor(purple ? .purple : nil)
            let host = NSHostingView(rootView: content)
            host.appearance = NSAppearance(named: contrast ? .accessibilityHighContrastAqua : (dark ? .darkAqua : .aqua))
            let fit = host.fittingSize
            #expect(fit.width == size.width)
            #expect(fit.height > 64 && fit.height <= size.height)
            // Two ordinary jobs fit one header line beside the controls, even on a narrow display.
            if !large && model.active.count == 2 && model.store.group == nil { #expect(fit.height < 188) }
            if !large, let group = model.store.group, group.isReady || group.status == .running {
                #expect(fit.height < 218)
            }
            if name == "complete-dark" { normalHeight = fit.height }
            if name == "larger-text" { #expect(fit.height > normalHeight) }
            print("Panel", name, fit)
            host.frame = CGRect(origin: .zero, size: fit)
            host.layoutSubtreeIfNeeded()
            if let folder = ProcessInfo.processInfo.environment["ARRIVE_TEST_RENDERS"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            }
        }
        try render("empty-light")
        try render("empty-narrow", width: 320)
        let shell = try send("sh", duration: 20)
        let sleep = try send("sleep", duration: 12)
        try render("selected-purple", purple: true)
        try render("selected-light")
        try render("selected-narrow", width: 320)
        model.toggleJob(shell.key)
        try render("one-selected", width: 320)
        model.toggleJob(shell.key)
        model.waitForSelection()
        try send("sleep", duration: 12, previous: sleep)
        try render("partial-dark", dark: true)
        try render("partial-narrow", width: 320)
        try render("partial-camera", width: 360, dark: true)
        try send("sh", duration: 20, previous: shell)
        try render("complete-dark", dark: true)
        try render("complete-light")
        try render("complete-narrow", width: 320)
        try render("complete-camera", width: 360, dark: true)
        try render("high-contrast", contrast: true)
        try render("solid", opaque: true)
        try render("larger-text", large: true)
        model.dismissGroup()
        model.dismiss(model.clearable)
        let long = String(repeating: "long-command-", count: 8)
        let first = try send(long, duration: 120)
        try send(long, duration: 130)
        try render("duplicates-large", large: true)
        try render("duplicates-narrow", width: 320)
        model.waitForSelection()
        try send(long, duration: 120, previous: first, outcome: .failed)
        try render("failed-camera", width: 360, dark: true)
        try render("failed-narrow", width: 320)
    }

    @Test func retargetPreservesPositionAndVelocity() {
        let target = NotchMotion.Position(1, NotchPeek.maximumHeight)
        let opening = NotchMotion(from: .zero, to: target, velocity: .zero)
        let position = opening.value(at: 0.11)
        let velocity = opening.velocity(at: 0.11)
        #expect((0.4...0.7).contains(position.first))
        #expect(velocity.first > 0 && velocity.second > 0)
        let closing = NotchMotion(from: position, to: .zero, velocity: velocity)
        #expect(abs(closing.value(at: 0).first - position.first) < 0.00001)
        #expect(abs(closing.velocity(at: 0).second - velocity.second) < 0.001)
        #expect(closing.value(at: 1 / 120.0).first > position.first)
        #expect(closing.value(at: closing.duration) == .zero)
        #expect(opening.value(at: opening.duration) == target)
        #expect(NotchMotion.reveal(at: position.first) == 0)
        #expect(NotchMotion.reveal(at: 1.02) == 1)
    }

    @Test func shapeAndCameraShareOneCenter() {
        let camera = CGSize(width: 185, height: 32)
        let bounds = CGRect(x: 0, y: 0, width: 494, height: 270)
        for i in 0...102 {
            let t = CGFloat(i) / 100
            let shape = NotchOutline(camera: camera, offset: 0, platformWidth: 470,
                                     progress: t, depth: t * NotchPeek.maximumHeight)
            let r = shape.path(in: bounds).boundingRect
            #expect(abs(r.midX - bounds.midX) < 0.01)
            #expect(r.minY == 0 && bounds.contains(r))
            #expect(abs(r.width - (camera.width + 285 * t)) < 0.01)
            #expect(abs(r.height - (camera.height + NotchPeek.maximumHeight * t)) < 0.01)
        }
    }

    @Test func interruptedEventHandsOffToHoverAndReversesWithinFixedWindow() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let placement = try #require(NotchPlacement(screen: screen))
        let camera = placement.frame
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        // Slow the spring so the pointer can land during the first reveal
        // and reverse the two simultaneous springs before either one settles.
        let notch = NotchPanelPresenter(model: model, reduceMotion: { false }, speed: 0.5, trackMouse: false)
        defer {
            notch.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
        }
        let build = try send("build", duration: 2)
        let failure = try send("build", duration: 2, previous: build, outcome: .failed)
        try send("export", duration: 3)
        try send("download", duration: 4)
        notch.refresh(summary: Summary(model), visible: true, screens: [screen])
        let window = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(window.contentView as? NotchHostingView)
        let content = host.rootView.content
        let frame = window.frame
        let hit = CGPoint(x: frame.width / 2, y: frame.height - camera.height / 2)
        func sample(until reached: (CGRect) -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                try await Task.sleep(for: .milliseconds(5))
                let rect = try #require(host.presentedPath).boundingBoxOfPath
                try #require(rect.width >= camera.width && rect.height >= camera.height)
                try #require(rect.width < frame.width && rect.height < frame.height)
                try #require(rect.minY == 0 && abs(rect.midX + frame.minX - camera.midX) < 0.01)
                try #require(window.frame == frame && !window.isKeyWindow)
                if reached(rect) { return }
            } while .now < deadline
            Issue.record("Missed an intermediate notch shape or the settled destination.")
        }
        notch.enqueue(NotchEvent(.failed(failure), model: model))
        try await sample { (12...85).contains($0.width - camera.width) }
        try #require(notch.currentEvent?.kind == .failed)
        host.onPointer?(CGPoint(x: camera.midX, y: camera.midY))
        try await sample { content.isOpen && $0.width > camera.width + 132 && $0.width < placement.platformWidth - 20 }
        // The hidden SwiftUI controls already have their final frames.
        // During early reveal, only the host should receive a click.
        #expect(notch.currentEvent == nil && host.hitTest(hit) === host)

        // Crossing out cancels hit testing immediately. A returning pointer
        // can still reverse the closing surface beyond the physical camera.
        host.onPointer?(nil)
        try #require(!content.isOpen && window.ignoresMouseEvents)
        #expect(host.hitTest(hit) == nil)
        try await sample { (40...100).contains($0.width - camera.width) }
        host.onPointer?(CGPoint(x: camera.maxX + 4, y: camera.midY))
        try #require(content.isOpen && !window.ignoresMouseEvents)
        try await sample { content.settled && abs($0.width - placement.platformWidth) < 0.01 &&
            abs($0.height - camera.height - 134) < 0.01 }
        #expect(host.hitTest(hit) != nil)
        host.onPointer?(nil)
        try await sample { !content.isOpen && $0.size == camera.size }
        #expect(window.ignoresMouseEvents && host.hitTest(hit) == nil)
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_MOTION"] == "1"))
    func liveWindowTransitions() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first { NotchPlacement(screen: $0) != nil })
        let placement = try #require(NotchPlacement(screen: screen))
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let notch = NotchPanelPresenter(model: model, reduceMotion: { false }, trackMouse: false)
        let details = DetailsPresenter(model: model)
        defer {
            details.close(animated: false)
            notch.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
        }
        try send("sleep", duration: 12)
        try send("sh", duration: 20)
        notch.refresh(summary: Summary(model), visible: true, screens: [screen])
        let window = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(window.contentView as? NotchHostingView)
        let panel = try #require(window as? FloatingPanel)
        try await Task.sleep(for: .milliseconds(250))
        let calls = panel.setFrameCount
        let point = CGPoint(x: placement.frame.midX, y: placement.frame.minY - 3)
        func measure(_ label: String, opening: Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(1000))
            var samples = [CGFloat]()
            while .now < deadline {
                let p = host.presentedProgress
                if samples.last != p { samples.append(p) }
                try await Task.sleep(for: .milliseconds(5))
            }
            print(label, "samples", samples.count, "min", samples.min() ?? -1, "max", samples.max() ?? -1,
                  "end", host.presentedProgress, "frame changes", panel.setFrameCount - calls)
            #expect(samples.contains { $0 > 0.01 && $0 < 0.99 })
            #expect(abs(host.presentedProgress - (opening ? 1 : 0)) < 0.01)
            #expect(window.frame == placement.windowFrame)
            #expect(window.ignoresMouseEvents != opening)
            #expect(panel.setFrameCount == calls)
            #expect(host.rootView.content.settled == opening)
        }
        #expect(window.ignoresMouseEvents)
        host.onPointer?(point)
        #expect(notch.requestingHighRate && !host.rootView.content.isOpen)
        host.onPointer?(nil)
        #expect(!notch.requestingHighRate)
        host.onPointer?(point)
        try await measure("Hover open", opening: true)
        #expect(!notch.requestingHighRate)
        let firstReading = host.rootView.content.displayDate
        try await Task.sleep(for: .milliseconds(1100))
        #expect(host.rootView.content.displayDate > firstReading)
        // During collapse a returning pointer can still land on the drawn
        // platform outside the resting camera, without blocking clicks.
        notch.setPreviewOpen(false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while host.presentedProgress > 0.85 && .now < deadline {
            try await Task.sleep(for: .milliseconds(4))
        }
        #expect(!host.rootView.content.needsClock)
        let edge = CGPoint(x: placement.frame.maxX + 12, y: placement.frame.midY)
        try #require(window.ignoresMouseEvents && !placement.acceptsHover(at: edge))
        try #require(host.containsSurface(edge))
        #expect(host.animationRate == Float(screen.maximumFramesPerSecond))
        host.onPointer?(edge)
        #expect(host.rootView.content.isOpen && !window.ignoresMouseEvents)
        try await measure("Reopen during collapse", opening: true)
        host.onPointer?(nil)
        try await measure("Hover close", opening: false)
        let icon = CGRect(x: screen.frame.maxX - 120, y: placement.frame.minY, width: 30, height: 32)
        details.show(anchor: icon, screen: screen)
        let dialog = try #require(NSApp.windows.first { $0.isVisible && $0.title == "Arrive" })
        let dialogPanel = try #require(dialog as? FloatingPanel)
        let before = dialogPanel.setFrameCount
        try await Task.sleep(for: .milliseconds(480))
        #expect(dialogPanel.setFrameCount == before)
        #expect(dialog.frame.maxY == floor(min(screen.visibleFrame.maxY, placement.frame.minY)) - 6)
        details.close()
        try await Task.sleep(for: .milliseconds(60))
        details.show(anchor: icon, screen: screen)
        try await Task.sleep(for: .milliseconds(480))
        #expect(dialog.isVisible && dialog.alphaValue == 1 && !dialog.ignoresMouseEvents)
        details.close()
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while dialog.isVisible && .now < closeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!dialog.isVisible)
        #expect(dialog.contentView == nil)
        #expect(dialogPanel.setFrameCount == before)
    }
    #endif
}
