import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A running download the way macOS shows one: icon, name, bar, size and time
/// left. The same in the open notch and in the panel.
struct DownloadRow: View {
    let row: JobPresentation
    let now: Date
    /// In line with the agents' badges.
    var besideAgents = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        HStack(spacing: besideAgents ? 6 : 8) {
            Image(nsImage: Self.icon(row)).resizable().interpolation(.high).scaledToFit().frame(width: besideAgents ? 21 : 24, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: row.title).font(.system(size: 12, weight: .semibold)).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let part = row.progress {
                        Text("\(Int(part * 100))%").font(.system(size: 11, weight: .medium).monospacedDigit()).fixedSize()
                    }
                }
                bar
                Text(verbatim: row.downloadLine(at: now)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.second)
            }
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spokenLabel(at: now))
    }

    /// Without a known size it stays empty, and the line below still counts.
    private var bar: some View {
        GeometryReader { space in
            let part = min(1, max(0, row.progress ?? 0))
            Capsule().fill(.primary.opacity(0.18))
            Capsule().fill(row.isHeld ? Color.secondary : .blue)
                .frame(width: part == 0 ? 0 : max(4, space.size.width * part))
                .animation(reduced ? nil : .smooth(duration: 0.4), value: part)
        }
        .frame(height: 4)
    }

    /// The kind of file. The browser, while it keeps the name to itself.
    private static func icon(_ row: JobPresentation) -> NSImage {
        let kind = row.isNamed ? (row.title as NSString).pathExtension.lowercased() : ""
        let key = (kind.isEmpty ? "app " + (row.appBundle ?? "") : "file " + kind) as NSString
        if let known = icons.object(forKey: key) { return known }
        let image = if !kind.isEmpty { NSWorkspace.shared.icon(for: UTType(filenameExtension: kind) ?? .data) }
            else if let bundle = row.appBundle, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                NSWorkspace.shared.icon(forFile: app.path)
            } else { NSWorkspace.shared.icon(for: .data) }
        icons.setObject(image, forKey: key)
        return image
    }
    private static let icons: NSCache<NSString, NSImage> = { let cache = NSCache<NSString, NSImage>(); cache.countLimit = 32; return cache }()
}

extension JobPresentation {
    var showsBar: Bool { isDownload && status == .running }
    /// Paused, or waiting for something in the browser.
    var isHeld: Bool { downloadDetail != nil && progress != 1 }

    func downloadLine(at now: Date) -> String {
        guard status == .running else { return [statusLabel, size].compactMap { $0 }.joined(separator: " · ") }
        let left = downloadDetail == nil ? eta.flatMap { Self.left($0.timeIntervalSince(now)) } : nil
        let parts = [downloadDetail, size, left].compactMap { $0 }
        return parts.isEmpty ? "Starting" : parts.joined(separator: " · ")
    }

    /// A browser's guess jumps about, so the longer it is, the rounder.
    static func left(_ seconds: TimeInterval) -> String? {
        guard seconds > 0 else { return nil }
        if seconds < 60 { return "\(Int(seconds.rounded(.up))) sec left" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min left" }
        if minutes < 180 { return minutes % 60 == 0 ? "\(minutes / 60) hr left" : "\(minutes / 60) hr \(minutes % 60) min left" }
        let hours = Int((seconds / 3600).rounded())
        return hours < 24 ? "\(hours) hr left" : "More than a day left"
    }
}
