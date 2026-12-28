import AppKit
import HubCore
import Testing
@testable import Arrive

@MainActor
struct StretchTests {
    @Test func stretchSpringKeepsBothLinesCenteredOnCamera() throws {
        let open = NotchMotion(from: .zero, to: .zero, velocity: .zero, toWings: 1)
        let close = NotchMotion(from: .zero, to: .zero, velocity: .zero, fromWings: 1)
        for width: CGFloat in [170, 185, 220, 302] {
            let display = CGRect(x: -1512, y: 0, width: 1512, height: 982)
            let left = CGRect(x: display.minX, y: 950, width: (1512 - width) / 2, height: 32)
            let right = left.offsetBy(dx: left.width + width, dy: 0)
            let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
            var peak: CGFloat = 0, previous: CGFloat = 1
            for i in 0...90 {
                let time = Double(i) / 120
                let e = open.wings(at: time)
                let rect = placement.path(at: .zero, stretch: e).boundingBoxOfPath
                #expect(rect.minY == 0 && abs(rect.height - 32 - 52 * e) < 0.001)
                #expect(abs(rect.midX + placement.windowFrame.minX - placement.frame.midX) < 0.001)
                #expect(abs(rect.width - width - 112 * e) < 0.001)
                #expect(rect.minX >= 0 && rect.maxX <= placement.windowFrame.width)
                #expect(abs(rect.minX + placement.windowFrame.minX - left.maxX + placement.wings.left * e) < 0.001)
                #expect(abs(rect.maxX + placement.windowFrame.minX - right.minX - placement.wings.right * e) < 0.001)
                peak = max(peak, e)
                let retract = close.wings(at: time)
                #expect(retract <= previous && retract >= 0)
                previous = retract
            }
            #expect((1.01...1.03).contains(peak))
            #expect(previous == 0)
            #expect(placement.wings.left == 56 && placement.wings.right == 56)
            let full = placement.path(at: .zero, stretch: 1).boundingBoxOfPath
            #expect(full.size == CGSize(width: width + 112, height: 84))
        }
    }

    #if DEBUG
    @Test(arguments: [false, true])
    func eventRestoresCameraPixelsAndClickThrough(reduced: Bool) async throws {
        _ = NSApplication.shared
        guard NSScreen.screens.contains(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let defaults = try #require(UserDefaults(suiteName: "Stretch-" + UUID().uuidString))
        let model = HubModel(defaults: defaults)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { reduced }, speed: 3, trackMouse: false)
        defer {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
        }
        model.onEvent = { [weak presenter] event in presenter?.enqueue(event) }
        let now = Date()
        let id = UUID().uuidString.lowercased()
        try model.accept(Activity(source: "cli.zsh", id: id, seq: 1,
                                  title: "a-very-long-command-with-arguments-removed", state: .failed,
                                  startedAt: now, updatedAt: now))
        let panel = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        } as? FloatingPanel)
        let host = try #require(panel.contentView as? NotchHostingView)
        let placement = try #require(host.rootView.content.placement)
        let calls = panel.setFrameCount
        #expect(panel.ignoresMouseEvents && presenter.requestingHighRate)
        try await Task.sleep(for: .milliseconds(550))
        let message = try #require(presenter.currentEvent)
        #expect(message.kind == .failed && message.key?.id == id)
        #expect(message.title == "a-very-long-command-with-arguments-removed")
        #expect(message.pill == nil)
        let shape = try #require(host.presentedPath).boundingBoxOfPath
        #expect(abs(shape.height - placement.frame.height - 52) < 0.01)
        #expect(abs(shape.width - placement.frame.width - 112) < 0.01)
        #expect(abs(shape.midX + panel.frame.minX - placement.frame.midX) < 0.01)
        #expect(!panel.ignoresMouseEvents && !host.rootView.content.isOpen)
        presenter.finishPreviewEvent()
        try await Task.sleep(for: .milliseconds(520))
        #expect(host.presentedProgress == 0 && !presenter.requestingHighRate)
        #expect(panel.ignoresMouseEvents && panel.setFrameCount == calls)
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        let camera = placement.frame.offsetBy(dx: -placement.windowFrame.minX, dy: -placement.frame.minY)
        let bytes = try #require(image.bitmapData)
        try #require(image.bitsPerSample == 8 && image.samplesPerPixel == 4 && image.hasAlpha)
        let alpha = image.bitmapFormat.contains(.alphaFirst) ? 0 : 3
        var inside = 0, outside = 0
        for y in 0..<image.pixelsHigh {
            let row = bytes.advanced(by: y * image.bytesPerRow)
            for x in 0..<image.pixelsWide where row[4 * x + alpha] != 0 {
                if camera.contains(CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)) {
                    inside += 1
                } else { outside += 1 }
            }
        }
        #expect(inside > 0 && outside == 0)
    }
    #endif
}
