import AppKit
import Testing
@testable import Arrive

/// macOS draws an app's icon in another process, which may not answer.
@MainActor struct AppIconsTests {
    /// A picture of its own. Nothing is left for macOS to draw later.
    private func check(_ icon: NSImage, _ key: String, in icons: AppIcons) {
        #expect(icon.representations.count == 1 && icon.representations.first is NSBitmapImageRep)
        #expect(icon.representations.first?.pixelsWide == 256)
        #expect(icons.ready(key) === icon)
    }

    @Test func iconsAreDrawnBeforeTheyAreShown() async throws {
        let icons = AppIcons(), drawn = Counter(), onMain = Counter()
        // Like an app's icon, it draws itself only when it is needed.
        let icon = try #require(await icons.icon("late") {
            NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                drawn.add()
                if Thread.isMainThread { onMain.add() }
                NSColor.red.setFill()
                rect.fill()
                return true
            }
        })
        let before = drawn.count
        #expect(before > 0 && onMain.count == 0)
        check(icon, "late", in: icons)
        let shown = try #require(icon.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(shown.width == 256 && drawn.count == before)
    }

    /// On one of GitHub's Macs, macOS doesn't answer for minutes. So first
    /// ask it without Arrive's code. If it answers, Arrive must have the icon.
    @Test func aRealAppHasItsIcon() async throws {
        let find: @Sendable () -> NSImage? = { NSWorkspace.shared.icon(forFile: "/System/Applications/Calculator.app") }
        let answered = Counter(), start = ContinuousClock.now
        DispatchQueue.global(qos: .userInitiated).async {
            if find()?.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil { answered.add() }
        }
        while answered.count == 0, start.duration(to: .now) < .seconds(20) { try await Task.sleep(for: .milliseconds(10)) }
        print("macOS's icon of Calculator:", answered.count == 0 ? "none" : "there", "after", start.duration(to: .now))
        let icons = AppIcons()
        let icon = await icons.icon("calculator", find: find)
        if answered.count > 0 { check(try #require(icon), "calculator", in: icons) }
        // Without an answer it was given up, or this test would hang here.
    }

    @Test func aStuckIconIsGivenUpAndStillUsedWhenItComes() async throws {
        let icons = AppIcons(patience: .milliseconds(50)), gate = DispatchSemaphore(value: 0), asked = Counter()
        let find: @Sendable () -> NSImage? = {
            asked.add()
            gate.wait()
            return NSImage(systemSymbolName: "star", accessibilityDescription: nil)
        }
        #expect(await icons.icon("stuck", find: find) == nil)
        // Asking again doesn't block another thread.
        #expect(await icons.icon("stuck", find: find) == nil)
        #expect(asked.count == 1)
        gate.signal()
        for _ in 0..<500 where icons.ready("stuck") == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(icons.ready("stuck") != nil)
    }

    /// An app may be installed later.
    @Test func aMissingAppIsLookedForAgain() async {
        let icons = AppIcons(), asked = Counter()
        #expect(await icons.icon("none") { asked.add(); return nil } == nil)
        #expect(await icons.icon("none") { asked.add(); return nil } == nil)
        #expect(asked.count == 2)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
