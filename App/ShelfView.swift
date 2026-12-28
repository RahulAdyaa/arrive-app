import AppKit
import SwiftUI

/// The kept files in the clicked panel. Drag one out, or all of them.
struct ShelfView: View {
    let shelf: FileShelf
    let files: [FileShelf.File]

    static func dragLabel(_ files: [FileShelf.File]) -> String { "Drag all \(files.filter { !$0.missing }.count) files" }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text("Files").font(.callout.weight(.semibold))
                Spacer()
                if files.lazy.filter({ !$0.missing }).count > 1 {
                    Label("Drag All", systemImage: "square.stack.3d.up")
                        .font(.callout).foregroundStyle(.second)
                        .overlay { FileDrag(label: Self.dragLabel(files), urls: { shelf.draggable(files) }) }
                }
                Button("Clear") { shelf.clear() }
                    .buttonStyle(.link).font(.callout)
                    .help("Forget these files. The files themselves stay where they are.")
            }
            ForEach(files) { file in
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path))
                            .resizable().frame(width: 24, height: 24)
                        Text(verbatim: file.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if file.missing { Text("Missing").font(.footnote).foregroundStyle(.second) }
                    }
                    .opacity(file.missing ? 0.5 : 1)
                    .contentShape(Rectangle())
                    .overlay {
                        if !file.missing { FileDrag(label: file.name, urls: { shelf.draggable([file]) }) }
                    }
                    Button("Remove \(file.name)", systemImage: "xmark.circle") { shelf.remove(file.id) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.second)
                        .help("Forget this file")
                }
                .frame(minHeight: 34)
            }
        }
    }
}

/// SwiftUI's own dragging lets the Finder move a file away. This one offers a
/// copy or a link only. A click shows the file in the Finder.
struct FileDrag: NSViewRepresentable {
    let label: String
    let urls: () -> [URL]

    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ view: Source, context: Context) {
        view.urls = urls
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel(label)
        view.setAccessibilityHelp("Drag to another app, or press to show in Finder")
        view.toolTip = "Drag to another app. Click to show in Finder."
    }

    final class Source: NSView, NSDraggingSource {
        var urls: () -> [URL] = { [] }
        var show: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
        private var start: NSEvent?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func accessibilityPerformPress() -> Bool { reveal() }

        override func mouseDown(with event: NSEvent) { start = event.clickCount == 1 ? event : nil }

        /// Only a press that never became a drag.
        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            _ = reveal()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start, hypot(event.locationInWindow.x - start.locationInWindow.x,
                                   event.locationInWindow.y - start.locationInWindow.y) > 3 else { return }
            self.start = nil
            let items = Self.items(urls(), at: convert(start.locationInWindow, from: nil))
            if !items.isEmpty { beginDraggingSession(with: items, event: start, source: self) }
        }

        static func items(_ urls: [URL], at point: NSPoint) -> [NSDraggingItem] {
            urls.enumerated().map { index, url in
                let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                let step = CGFloat(min(index, 4)) * 4
                item.setDraggingFrame(NSRect(x: point.x - 16 + step, y: point.y - 16 - step, width: 32, height: 32),
                                      contents: NSWorkspace.shared.icon(forFile: url.path))
                return item
            }
        }

        @discardableResult private func reveal() -> Bool {
            let files = urls()
            guard !files.isEmpty else { return false }
            show(files)
            return true
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { Self.allowed }
        static let allowed: NSDragOperation = [.copy, .link]
    }
}
