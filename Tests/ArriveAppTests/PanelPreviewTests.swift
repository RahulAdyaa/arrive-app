import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor struct PanelPreviewTests {
    @Test func panelAndSetupFitInBothAppearances() async throws {
        _ = NSApplication.shared
        let suite = "ArrivePanelLayout-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let quiet = HubModel(defaults: defaults)
        defaults.set(true, forKey: "showMusic")
        let model = HubModel(defaults: defaults)
        defer {
            quiet.stop()
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        let now = Date()
        func panel(_ name: String, _ source: HubModel, width: CGFloat = 360,
                   height: CGFloat = 500, large: Bool = false) throws {
            let view = ActivityPanel(model: source, limit: CGSize(width: width, height: height),
                                     close: {}, solid: true, snapshotDate: now)
            // At larger text the three 44 pt rows must
            // be visible alongside the heading even without scrolling.
            let stacked = large && source.visible.isEmpty
            let heights: ClosedRange<CGFloat> = stacked ? 240...340 : 120...height
            try render(view.dynamicTypeSize(large ? .accessibility2 : .large), name: name,
                       width: width, heights: heights)
        }

        try panel("empty-off", quiet)
        for upgrade in [false, true] {
            let card = PlaybackSetupCard(turnOn: {}, declineNowPlaying: upgrade ? {} : nil)
                .frame(width: 422, height: 78)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .background(Color(nsColor: .windowBackgroundColor))
            try render(card, name: upgrade ? "setup-upgrade" : "setup", width: 422, heights: 78...78)
        }
        try panel("empty", model)
        try panel("narrow", model, width: 320)
        try panel("large-text", model, large: true)
        try panel("wide", model, width: 360)
        model.setSound(SoundApp(key: "web", name: "Web audio", path: "", pid: 42))
        try panel("sound", model)
        model.setSound(nil)
        await MusicPlayerIcon.prepare(.appleMusic)
        model.setSong(MusicTrack(source: .appleMusic, title: "Evening Trains", artist: "North Window",
                                 isPlaying: true, canControl: true))
        #expect(model.song != nil)
        try panel("music", model)
        try panel("music-narrow", model, width: 320)
        for (index, title) in ["Compile", "Run tests"].enumerated() {
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                      title: title, state: .running,
                                      startedAt: now.addingTimeInterval(index == 0 ? -89 : -31), updatedAt: now))
        }
        try panel("jobs", model)
        model.waitForSelection()
        #expect(model.store.group?.members.count == 2)
        try panel("group", model)
        try panel("short", model, width: 320, height: 180, large: true)
    }

    private func render<V: View>(_ view: V, name: String, width: CGFloat, heights: ClosedRange<CGFloat>) throws {
        for dark in [false, true] {
            for scale in [CGFloat(1), 2] {
                let host = NSHostingView(rootView: view
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.displayScale, scale))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                #expect(size.width == width && heights.contains(size.height), "\(name) measured \(size)")
                guard let folder = ProcessInfo.processInfo.environment["ARRIVE_Q152_RENDERS"] else { continue }
                let panel = FloatingPanel(shadow: false)
                panel.appearance = host.appearance
                panel.setContentSize(size)
                panel.contentView = host
                defer { panel.contentView = nil }
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = size
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                let file = "\(name)-\(dark ? "dark" : "light")-\(Int(scale))x.png"
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(file),
                              options: .withoutOverwriting)
            }
        }
    }
}
