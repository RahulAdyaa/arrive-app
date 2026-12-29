import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

/// People look for the word. It gives way to the gear only when it must.
@MainActor
struct SettingsButtonTests {
    private final class Seen: @unchecked Sendable { var form: HeaderForm? }

    private let now = Date()

    private func add(_ model: HubModel, _ title: String, _ state: ActivityState = .running, id: String = UUID().uuidString.lowercased(), seq: Int = 1) throws -> String {
        try model.accept(Activity(source: "cli", id: id, seq: seq, title: title, state: state,
                                  startedAt: now - 60, updatedAt: now + Double(seq)))
        return id
    }

    /// The form of the header, after checking that nothing is drawn outside.
    private func header(_ model: HubModel, width: CGFloat = 360, type: DynamicTypeSize = .large, name: String) throws -> HeaderForm? {
        var form: HeaderForm?
        for dark in [true, false] {
            let seen = Seen()
            let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: width, height: 700), close: {},
                                                            solid: true, snapshotDate: .now)
                .onPreferenceChange(HeaderForm.Key.self) { seen.form = $0 }
                .dynamicTypeSize(type).environment(\.colorScheme, dark ? .dark : .light))
            let panel = FloatingPanel(shadow: false)
            panel.activeLook = true
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.appearance = panel.appearance
            panel.setContentSize(host.fittingSize)
            panel.contentView = host
            defer { panel.contentView = nil }
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: .now + 0.05)
            #expect(host.fittingSize.width == width, "\(name)")
            let size = host.bounds.size, scale = 2.0
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            // Beside the content there is only the panel's own colour.
            func color(_ x: Double, _ y: Double) -> NSColor? { bitmap.colorAt(x: Int(x * scale), y: Int(y * scale)) }
            let plain = try #require(color(13, 34))
            for y in stride(from: 28.0, to: 80, by: 0.5) {
                for x in [12.0, 13, size.width - 14, size.width - 12] {
                    let here = try #require(color(x, y))
                    #expect(abs(here.brightnessComponent - plain.brightnessComponent) < 0.02, "\(name) draws at \(x), \(y)")
                }
            }
            if let folder = ProcessInfo.processInfo.environment["ARRIVE_SETTINGS_SHOTS"] {
                try #require(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + (dark ? "-dark" : "-light") + ".png"))
            }
            form = seen.form
        }
        return form
    }

    @Test func theWordShowsAndGivesWayToTheGear() async throws {
        _ = NSApplication.shared
        let suite = "ArriveSettingsButton-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }

        #expect(try header(model, name: "empty") == .named)
        #expect(try header(model, width: 320, name: "empty-narrow") == .named)
        #expect(try header(model, type: .accessibility2, name: "empty-large") != nil)
        let first = try add(model, "Compile")
        _ = try add(model, "Run tests")
        #expect(try header(model, name: "busy") == .named)
        #expect(try header(model, type: .accessibility5, name: "busy-largest") != nil)
        // The longest heading there is.
        model.waitForSelection()
        _ = try add(model, "Compile", .cancelled, id: first, seq: 2)
        #expect(model.store.group?.headline == "A job was cancelled")
        #expect(try header(model, name: "longest") == .named)
        #expect(try header(model, width: 320, name: "longest-narrow") == .named)
        #expect(try header(model, width: 320, type: .accessibility5, name: "longest-narrow-largest") == .named)
        // Narrower than any panel so far, so that it has to give way.
        #expect(try header(model, width: 280, name: "gear") == .gear)
        #expect(try header(model, width: 230, name: "stacked") == .stacked)
    }

    /// Opens a real menu for a moment, so only when asked.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_SETTINGS_SHOTS"] != nil))
    func aClickOpensTheSortedMenu() async throws {
        _ = NSApplication.shared
        let suite = "ArriveSettingsMenu-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {}, solid: true))
        let panel = FloatingPanel(shadow: false)
        panel.setContentSize(host.fittingSize)
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -4_000, y: -4_000))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil); panel.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        final class Found: @unchecked Sendable { var lines: [String] = [] }
        let found = Found()
        let watch = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            let menu = note.object as? NSMenu
            MainActor.assumeIsolated {
                func list(_ menu: NSMenu, _ indent: String) {
                    menu.update()
                    for item in menu.items {
                        found.lines.append(indent + (item.isSeparatorItem ? "---" : item.title))
                        if let sub = item.submenu { list(sub, indent + "  ") }
                    }
                }
                if let menu, found.lines.isEmpty { list(menu, "") }
                menu?.cancelTracking()
            }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 300, y: host.bounds.height - 29),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        try await Task.sleep(for: .milliseconds(300))
        print("MENU\n" + found.lines.joined(separator: "\n"))
        for group in ["Connect Agents…", "Set Up Arrive…", "Agents", "Music and Sound", "Files and Downloads", "General", "For Developers", "Quit Arrive"] {
            #expect(found.lines.contains(group))
        }
    }
}
