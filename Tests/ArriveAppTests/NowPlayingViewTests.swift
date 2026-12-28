import AppKit
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct NowPlayingViewTests {
    @Test func setupDisclosesTitlesAndOnlyOffersOnAnEmptyHover() throws {
        guard #available(macOS 14.2, *) else { return }
        _ = NSApplication.shared
        #expect(PlaybackSetup.disclosure.contains(PlaybackSetup.nowPlayingDisclosure))
        #expect(PlaybackSetup.nowPlayingDisclosure.contains("titles, artists and covers from other apps"))
        #expect(PlaybackSetup.nowPlayingDisclosure.contains("saves nothing"))

        let suite = "NowPlayingOffer-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "hasLaunched")
        defaults.set(true, forKey: "showAnySound")
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        let empty = NotchPeek(model: model)
        #expect(empty.offerNowPlaying && !empty.offerPlayback && empty.height == 94)
        try PeekCardRenderTests().render(empty, summary: Summary(model), dark: true,
                                         name: "now-playing-offer", outputKey: "ARRIVE_Q15_RENDERS")
        model.startStopwatch()
        #expect(!NotchPeek(model: model).offerNowPlaying)
        model.resetStopwatch()
        model.setSound(SoundApp(key: "browser", name: "Browser", path: "", pid: 1))
        #expect(!NotchPeek(model: model).offerNowPlaying)
        model.setSound(nil)
        model.updateAudioAccess(.denied)
        let help = NotchPeek(model: model)
        #expect(help.helpOnly && !help.offerNowPlaying)
    }

    @Test func notNowDismissesOnlyTheTitleOfferAndLeavesTheMenuAvailable() throws {
        guard #available(macOS 14.2, *) else { return }
        _ = NSApplication.shared
        let suite = "NowPlayingDismiss-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "showAnySound")
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        let peek = NotchPeek(model: model)
        try #require(peek.offerNowPlaying)
        let size = CGSize(width: 422, height: peek.cardHeight)
        let host = NSHostingView(rootView:
            PlaybackSetupCard(turnOn: model.requestNowPlaying,
                              declineNowPlaying: model.declineNowPlaying)
                .frame(width: size.width, height: size.height))
        let panel = show(host, size: size)
        defer { panel.orderOut(nil); panel.contentView = nil }
        try click(panel, CGPoint(x: size.width - 55, y: size.height / 2 - 16))
        #expect(defaults.object(forKey: "showNowPlaying") as? Bool == false)
        #expect(!NotchPeek(model: model).offerNowPlaying && model.showAnySound && !model.showNowPlaying)
        // The stale Turn On action cannot reverse a decision already made.
        model.requestNowPlaying()
        #expect(!model.showNowPlaying)

        let relaunched = HubModel(defaults: defaults)
        defer { relaunched.stop() }
        #expect(!relaunched.offersNowPlaying && !relaunched.showNowPlaying)
        relaunched.toggleNowPlaying()
        relaunched.declineNowPlaying()
        #expect(relaunched.showNowPlaying && defaults.bool(forKey: "showNowPlaying"))
    }

    private func show(_ host: NSView, size: CGSize) -> FloatingPanel {
        let panel = FloatingPanel(shadow: false)
        panel.setContentSize(size)
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -15_000, y: -15_000))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        #expect(host.fittingSize == size)
        return panel
    }

    private func click(_ panel: FloatingPanel, _ point: CGPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
    }
}
