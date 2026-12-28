import SwiftUI

/// The cache holds only installed app icons. Looking up a bundle does not open it.
@MainActor struct MusicPlayerIcon: View {
    let source: MusicSource
    private static var icons: [String: NSImage] = [:]
    @State private var loaded: (bundleID: String, icon: NSImage)?

    @discardableResult static func prepare(_ source: MusicSource) async -> NSImage? {
        await prepare(bundleID: source.bundleID)
    }

    @discardableResult static func prepare(bundleID id: String) async -> NSImage? {
        if let icon = icons[id] { return icon }
        let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            let workspace = NSWorkspace.shared
            guard let url = workspace.urlForApplication(withBundleIdentifier: id) else { return nil }
            return workspace.icon(forFile: url.path)
        }.value
        icons[id] = image
        return image
    }

    var body: some View {
        let id = source.bundleID
        Group {
            if let icon = loaded?.bundleID == id ? loaded?.icon : Self.icons[id] {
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
        if !path.isEmpty {
            return await Task.detached(priority: .userInitiated) {
                NSWorkspace.shared.icon(forFile: path)
            }.value
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white]))
    }
}

/// Icons are kept, so that opening the hover or panel shows them at once.
@MainActor struct SoundAppIcon: View {
    let app: SoundApp
    private static var icons: [String: NSImage] = [:]
    @State private var loaded: (app: SoundApp, icon: NSImage)?

    @discardableResult static func prepare(_ app: SoundApp) async -> NSImage? {
        if app.path.isEmpty { return nil }
        if let icon = icons[app.path] { return icon }
        let icon = await app.icon()
        icons[app.path] = icon
        return icon
    }

    var body: some View {
        Group {
            if let icon = loaded?.app == app ? loaded?.icon : Self.icons[app.path] {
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
