import AppKit
import Testing
@testable import Arrive

/// macOS draws an app's icon in another process, which may not answer.
@MainActor struct AppIconsTests {
    @Test func iconsAreDrawnBeforeTheyAreShown() async throws {
        let icons = AppIcons()
        let icon = try #require(await icons.icon("calculator") { NSWorkspace.shared.icon(forFile: "/System/Applications/Calculator.app") })
        // A picture of its own. Nothing is left for macOS to draw later.
        #expect(icon.representations.count == 1 && icon.representations.first is NSBitmapImageRep)
        #expect(icon.representations.first?.pixelsWide == 256)
        #expect(icons.ready("calculator") === icon)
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
