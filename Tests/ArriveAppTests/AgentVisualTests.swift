import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

@MainActor
struct AgentVisualTests {
    @Test func waitingTakesPriorityOverRunningJobs() throws {
        _ = NSApplication.shared
        let suite = "ArriveAgentHeadline-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(["codex"], forKey: "agentProviders")
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        model.agents.chime = {}
        let panel = ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {})
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                  title: "Build", state: .running, startedAt: .now - 30, updatedAt: .now))
        #expect(panel.heading == "1 running")
        for (session, heading) in [("a", "1 needs you"), ("b", "2 need you")] {
            model.agents.receive(.init(provider: .codex, session: session, event: "PreToolUse",
                                       at: .now - 1, owner: getpid(), tool: "request_user_input"))
            #expect(panel.heading == heading)
        }
        for session in ["a", "b"] {
            model.agents.receive(.init(provider: .codex, session: session, event: "Stop", owner: getpid()))
        }
        #expect(panel.heading == "1 running")
    }

    @Test func alertMarginsAndContinuousRestingEdge() throws {
        _ = NSApplication.shared
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 950, width: (display.width - 185) / 2, height: 32)
        let right = left.offsetBy(dx: left.width + 185, dy: 0)
        let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
        let content = NotchButton.Content()
        content.placement = placement
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.setContentSize(placement.windowFrame.size)
        host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
        panel.contentView = host
        defer { panel.contentView = nil }

        host.synchronize(event: NotchEvent(kind: .agent, title: "Codex", subtitle: "Has a question"))
        let alert = try #require(host.presentedPath?.boundingBoxOfPath)
        let bitmap = try render(host)
        let bytes = try #require(bitmap.bitmapData)
        var minX = bitmap.pixelsWide, maxX = 0
        for y in 0..<Int(placement.frame.height * 2) {
            let line = bytes.advanced(by: y * bitmap.bytesPerRow)
            for x in 0..<bitmap.pixelsWide where line[4 * x] > 100 {
                minX = min(minX, x)
                maxX = max(maxX, x + 1)
            }
        }
        let leading = CGFloat(minX) / 2 - alert.minX
        let trailing = alert.maxX - CGFloat(maxX) / 2
        #expect(leading >= 11 && trailing >= 11 && abs(leading - trailing) <= 1.5)

        for reduced in [false, true] {
            content.reduceMotion = reduced
            host.synchronize()
            host.showAttention(true)
            let resting = try #require(host.presentedPath?.boundingBoxOfPath)
            #expect(resting.width == placement.frame.width + NotchPlacement.markExtension)
            let image = try render(host)
            let line = try #require(image.bitmapData).advanced(by: (Int(resting.height * 2) - 1) * image.bytesPerRow)
            let join = Int((placement.frame.maxX - placement.windowFrame.minX) * 2)
            #expect((join - 28...join + 12).allSatisfy { line[4 * $0 + 3] == 255 })
            host.showAttention(false)
            #expect(host.presentedPath?.boundingBoxOfPath.width == placement.frame.width)
        }
    }

    private func render(_ host: NSView) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(host.bounds.width * 2), pixelsHigh: Int(host.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }
}
