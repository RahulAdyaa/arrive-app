import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct GlassTests {
    private let look = GlassLook(tint: GlassLook.tint)

    private func placement() throws -> NotchPlacement {
        try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                    left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                    right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    private func notch(_ look: GlassLook?, reduceMotion: Bool = false) throws -> (NotchHostingView, FloatingPanel) {
        _ = NSApplication.shared
        let suite = "ArriveGlass-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        model.setSong(MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window", isPlaying: true, canControl: true))
        let content = NotchButton.Content()
        content.placement = try placement()
        content.summary = Summary(model)
        content.snapshot = NotchPeek(model: model)
        content.look = look
        content.reduceMotion = reduceMotion
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.setContentSize(try placement().windowFrame.size)
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -15_000, y: -15_000))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        host.synchronize()
        return (host, panel)
    }

    private func move(_ host: NotchHostingView, open: Bool, event: NotchEvent? = nil) async {
        host.rootView.content.isOpen = open
        await withCheckedContinuation { done in host.animate(speed: 4, event: event) { done.resume() } }
    }

    @Test func glassNeedsMacOS26AndTransparency() {
        #expect(GlassLook.pick(available: true, solid: false, contrast: false) == GlassLook(tint: 0.4))
        #expect(GlassLook.pick(available: true, solid: false, contrast: true) == GlassLook(tint: 0.6))
        for contrast in [false, true] {
            #expect(GlassLook.pick(available: false, solid: false, contrast: contrast) == nil)
            #expect(GlassLook.pick(available: true, solid: true, contrast: contrast) == nil)
        }
    }

    @Test func theClosedNotchHasNoGlass() async throws {
        let (host, panel) = try notch(look)
        defer { panel.orderOut(nil); panel.contentView = nil }
        #expect(host.glass == nil && host.blackness == 1)
        await move(host, open: true)
        #expect(host.glass != nil && host.blackness == 0)
        host.finishReveal()
        #expect(host.glass?.masked == false)
        await move(host, open: false)
        #expect(host.glass == nil && host.blackness == 1)
        // A reset without any motion ends it too.
        await move(host, open: true)
        host.rootView.content.isOpen = false
        host.synchronize()
        #expect(host.glass == nil && host.blackness == 1)
    }

    @Test func theDwellPreparesTheGlassUnseen() async throws {
        let (host, panel) = try notch(look)
        defer { panel.orderOut(nil); panel.contentView = nil }
        host.prepareGlass()
        let glass = try #require(host.glass)
        #expect(glass.masked && glass.surround.opacity == 0 && host.blackness == 1)
        #expect(glass.mask.body.bounds.size == CGSize(width: 185, height: 32) && glass.shape?.depth == 140)
        // The pointer left again.
        host.dropGlass()
        #expect(host.glass == nil && host.blackness == 1)
        // It stayed, and the notch opens with what is there.
        host.prepareGlass()
        let ready = try #require(host.glass)
        // The end of the last closing must not uncover it.
        host.finishReveal()
        #expect(ready.masked && ready.shape?.depth == 140)
        await move(host, open: true)
        #expect(host.glass === ready && host.blackness == 0)
        host.dropGlass()
        #expect(host.glass === ready)
    }

    @Test func theGlassHasItsFinalShapeFromTheStart() async throws {
        let (host, panel) = try notch(look)
        defer { panel.orderOut(nil); panel.contentView = nil }
        host.rootView.content.isOpen = true
        host.animate(speed: 1) {}
        let shape = try #require(host.glass?.shape)
        #expect(shape.progress == 1 && shape.depth == 140 && host.glass?.masked == true)
        #expect(host.glass?.mask.body.animation(forKey: "size") != nil)
        host.synchronize()
        #expect(host.presentedPath?.boundingBoxOfPath.size == CGSize(width: 360, height: 172))
        #expect(shape.path(in: host.bounds).boundingRect.size == CGSize(width: 360, height: 172))
    }

    @Test func anEventIsGlassUntilItLeaves() async throws {
        let (host, panel) = try notch(look)
        defer { panel.orderOut(nil); panel.contentView = nil }
        await move(host, open: false, event: NotchEvent(kind: .done, title: "Paper boats", subtitle: "Finished"))
        #expect(host.glass?.shape?.stretch == 1 && host.blackness == 0)
        await move(host, open: false)
        #expect(host.glass == nil && host.blackness == 1)
    }

    @Test func withoutGlassEverythingStaysBlack() async throws {
        let (host, panel) = try notch(nil)
        defer { panel.orderOut(nil); panel.contentView = nil }
        for open in [true, false] {
            await move(host, open: open)
            #expect(host.glass == nil && host.blackness == 1)
        }
    }

    @Test func reduceMotionFadesTheGlassWithoutAMask() async throws {
        let (host, panel) = try notch(look, reduceMotion: true)
        defer { panel.orderOut(nil); panel.contentView = nil }
        host.rootView.content.isOpen = true
        host.animate(speed: 1) {}
        #expect(host.glass?.masked == false && host.blackness == 0)
        host.synchronize()
        await move(host, open: false)
        #expect(host.glass == nil && host.blackness == 1)
    }

    @Test func onlyOurPanelsAskForTheActiveLook() {
        _ = NSApplication.shared
        let panel = FloatingPanel(shadow: false)
        // Off, AppKit's own answer counts. This panel is not active.
        #expect(!panel.hasActiveLook())
        panel.activeLook = true
        #expect(panel.hasActiveLook() && !panel.isKeyWindow)
    }

    /// If this fails on a new macOS, the glass there has its dull look.
    @Test func macOSStillAsksForTheActiveLook() {
        guard #available(macOS 26, *) else { return }
        #expect(NSPanel.instancesRespond(to: Selector(("_hasActiveAppearance"))))
    }
}
