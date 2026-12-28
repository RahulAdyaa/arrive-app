import SwiftUI

/// macOS makes an app's icon in another process, and only when it is drawn. If
/// that process never answers, whoever draws waits forever. So each icon is
/// drawn here, off the main thread, and given up after a moment.
@MainActor final class AppIcons {
    static let shared = AppIcons()
    private let patience: Duration
    private var icons: [String: NSImage] = [:]
    private var waiting: [String: [UUID: CheckedContinuation<NSImage?, Never>]] = [:]

    init(patience: Duration = .seconds(3)) { self.patience = patience }

    func ready(_ key: String) -> NSImage? { icons[key] }

    /// Nil if there is none, or if macOS takes too long. One that comes late
    /// is there the next time.
    func icon(_ key: String, find: @escaping @Sendable () -> NSImage?) async -> NSImage? {
        if let icon = icons[key] { return icon }
        let id = UUID()
        return await withCheckedContinuation { reply in
            let first = waiting[key] == nil
            waiting[key, default: [:]][id] = reply
            Task {
                try? await Task.sleep(for: patience)
                waiting[key]?.removeValue(forKey: id)?.resume(returning: nil)
            }
            guard first else { return }
            // Not a Swift task: a stuck one would hold up all others.
            DispatchQueue.global(qos: .userInitiated).async {
                let picture = find().flatMap(Self.drawn)
                Task { @MainActor in self.finish(key, picture) }
            }
        }
    }

    private func finish(_ key: String, _ picture: CGImage?) {
        icons[key] = picture.map { image in
            let icon = NSImage(size: NSSize(width: 32, height: 32))
            icon.addRepresentation(NSBitmapImageRep(cgImage: image))
            return icon
        }
        for reply in (waiting.removeValue(forKey: key) ?? [:]).values { reply.resume(returning: icons[key]) }
    }

    /// Sharp up to 128 pt.
    private nonisolated static func drawn(_ icon: NSImage) -> CGImage? {
        let side = 256
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        graphics.imageInterpolation = .high
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = graphics
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }
}

/// Only icons of installed apps. Looking up a bundle does not open it.
@MainActor struct MusicPlayerIcon: View {
    let source: MusicSource
    @State private var loaded: (bundleID: String, icon: NSImage)?

    @discardableResult static func prepare(_ source: MusicSource) async -> NSImage? {
        await prepare(bundleID: source.bundleID)
    }

    @discardableResult static func prepare(bundleID id: String) async -> NSImage? {
        await AppIcons.shared.icon(id) {
            let workspace = NSWorkspace.shared
            return workspace.urlForApplication(withBundleIdentifier: id).map { workspace.icon(forFile: $0.path) }
        }
    }

    var body: some View {
        let id = source.bundleID
        Group {
            if let icon = loaded?.bundleID == id ? loaded?.icon : AppIcons.shared.ready(id) {
                Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "music.note").resizable().scaledToFit().padding(5)
                    .foregroundStyle(.second)
            }
        }
        .accessibilityHidden(true)
        .task(id: id) {
            guard let icon = await Self.prepare(source), !Task.isCancelled else { return }
            loaded = (id, icon)
        }
    }
}

extension SoundApp {
    @MainActor func icon() async -> NSImage? {
        if !path.isEmpty, let icon = await SoundAppIcon.prepare(self) { return icon }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white]))
    }
}

/// Icons are kept, so that opening the hover or panel shows them at once.
@MainActor struct SoundAppIcon: View {
    let app: SoundApp
    @State private var loaded: (app: SoundApp, icon: NSImage)?

    @discardableResult static func prepare(_ app: SoundApp) async -> NSImage? {
        let path = app.path
        if path.isEmpty { return nil }
        return await AppIcons.shared.icon(path) { NSWorkspace.shared.icon(forFile: path) }
    }

    var body: some View {
        Group {
            if let icon = loaded?.app == app ? loaded?.icon : AppIcons.shared.ready(app.path) {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: app.symbol).resizable().foregroundStyle(.second)
            }
        }
        .scaledToFit()
        .accessibilityHidden(true)
        .task(id: app) {
            guard let icon = await Self.prepare(app), !Task.isCancelled else { return }
            loaded = (app, icon)
        }
    }
}
