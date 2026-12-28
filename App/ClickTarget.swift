import AppKit
import SwiftUI

/// What a click on something opens, and how.
struct SourceLink {
    let label: String
    let open: () -> Void
}

extension View {
    /// Rows that open something light up under the pointer, as in macOS's own
    /// menus. SwiftUI's hover only works in an active window, which the notch
    /// never is. It lights up at once, as menus do: on macOS 15 a fade could
    /// stay at its start.
    func highlights(_ on: Bool = true, radius: CGFloat = 8, reach: CGSize = .zero) -> some View {
        modifier(Highlight(on: on, radius: radius, reach: reach))
    }

    /// A button if there is something to open, and plain otherwise.
    @ViewBuilder func opens(_ link: SourceLink?, radius: CGFloat = 8, reach: CGSize = .zero) -> some View {
        if let link {
            Button(action: link.open) { contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .highlights(radius: radius, reach: reach)
                .accessibilityHint(link.label)
        } else { self }
    }
}

private struct Highlight: ViewModifier {
    let on: Bool
    let radius: CGFloat
    let reach: CGSize
    @State private var over = false

    func body(content: Content) -> some View {
        content.background {
            if on {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.primary.opacity(over ? 0.1 : 0))
                    .overlay { PointerWatch(over: $over) }
                    .padding(.horizontal, -reach.width).padding(.vertical, -reach.height)
            }
        }
    }
}

struct PointerWatch: NSViewRepresentable {
    @Binding var over: Bool

    func makeNSView(context: Context) -> Watch { Watch() }

    func updateNSView(_ view: Watch, context: Context) {
        view.change = { if over != $0 { over = $0 } }
        // A closed notch gets no more events, so nobody says that it left.
        if over, view.window?.ignoresMouseEvents == true { DispatchQueue.main.async { over = false } }
    }

    final class Watch: NSView {
        var change: (Bool) -> Void = { _ in }

        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { change(true) }
        override func mouseExited(with event: NSEvent) { change(false) }
    }
}
