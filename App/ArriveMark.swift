import SwiftUI

/// The setup card crops the small icon to its tile. The header uses just
/// the letter and crossbar. The icon generator renders the full artboard.
/// Only that uses a Canvas: the first one in an app takes about 60 MB of
/// graphics memory for a moment, even while it is hidden. Shapes take none.
struct ArriveMark: View {
    var header = false
    var iconSize: Int?

    var body: some View {
        if iconSize == nil { shapes } else { artboard }
    }

    private var shapes: some View {
        ZStack {
            if !header {
                tile.fill(fade(rgb(0x4a515c), rgb(0x1b1f25), 0, 1024))
                Rectangle()
                    .fill(EllipticalGradient(stops: [.init(color: rgb(0x19d3b0).opacity(0.55), location: 0),
                                                     .init(color: rgb(0x19d3b0).opacity(0.45), location: 0.5),
                                                     .init(color: rgb(0x19d3b0).opacity(0), location: 1)]))
                    .scaleEffect(x: 0.92, y: 0.5, anchor: UnitPoint(x: 0.5, y: 0.81))
            }
            part { _, point in
                var letter = Path()
                letter.move(to: point(280, 762))
                letter.addLine(to: point(512, 276))
                letter.addLine(to: point(744, 762))
                return letter.strokedPath(StrokeStyle(lineWidth: point(120, 0).x - point(0, 0).x, lineCap: .round, lineJoin: .round))
            }
            .fill(header ? AnyShapeStyle(.primary) : AnyShapeStyle(fade(.white, rgb(0xc9d1d8), 276, 762)))
            part { rect, _ in Capsule().path(in: rect(272, 520, 480, 192)) }
                .fill(fade(rgb(0x7bffe0), rgb(0x17c7a2), 520, 712))
            if !header {
                part { rect, _ in
                    var bars = Path()
                    for (i, height) in [CGFloat(64), 120, 88].enumerated() {
                        bars.addPath(Capsule().path(in: rect(396 + CGFloat(i) * 98, 616 - height / 2, 36, height)))
                    }
                    return bars
                }
                .fill(rgb(0x06382e))
                tile.stroke(fade(.white.opacity(0.7), .white.opacity(0.1), 100, 400), lineWidth: 0.25)
            }
        }
        .accessibilityHidden(true)
    }

    private var tile: Part {
        part { rect, _ in
            RoundedRectangle(cornerRadius: rect(0, 0, 238, 0).width, style: .continuous).path(in: rect(100, 100, 824, 824))
        }
    }

    /// From one height to another on the icon's 1024-point square.
    private func fade(_ top: Color, _ bottom: Color, _ start: CGFloat, _ end: CGFloat) -> LinearGradient {
        let (span, middle): (CGFloat, CGFloat) = header ? (624, 519) : (824, 512)
        return LinearGradient(colors: [top, bottom], startPoint: UnitPoint(x: 0.5, y: 0.5 + (start - middle) / span),
                              endPoint: UnitPoint(x: 0.5, y: 0.5 + (end - middle) / span))
    }

    private struct Part: Shape {
        let span: CGFloat, middle: CGFloat
        let draw: @Sendable ((CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect, (CGFloat, CGFloat) -> CGPoint) -> Path

        func path(in box: CGRect) -> Path {
            let unit = min(box.width, box.height) / span
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: box.midX + (x - 512) * unit, y: box.midY + (y - middle) * unit)
            }
            return draw({ CGRect(origin: point($0, $1), size: CGSize(width: $2 * unit, height: $3 * unit)) }, point)
        }
    }

    private func part(_ draw: @escaping @Sendable ((CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect, (CGFloat, CGFloat) -> CGPoint) -> Path) -> Part {
        Part(span: header ? 624 : 824, middle: header ? 519 : 512, draw: draw)
    }

    private var artboard: some View {
        Canvas { context, size in
            let small = (iconSize ?? 0) < 128
            let span: CGFloat = header ? 624 : (iconSize == nil ? 824 : 1024)
            let unit = min(size.width, size.height) / span

            // Both SVGs use a top-left origin on a 1024-point square.
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: size.width / 2 + (x - 512) * unit,
                        y: size.height / 2 + (y - (header ? 519 : 512)) * unit)
            }
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(origin: point(x, y), size: CGSize(width: w * unit, height: h * unit))
            }
            func gradient(_ top: Color, _ bottom: Color, _ start: CGFloat, _ end: CGFloat) -> GraphicsContext.Shading {
                .linearGradient(Gradient(colors: [top, bottom]), startPoint: point(512, start), endPoint: point(512, end))
            }
            let tile = RoundedRectangle(cornerRadius: 238.08 * unit, style: .continuous)
                .path(in: rect(100, 100, 824, 824))
            if !header {
                if iconSize != nil {
                    var shadow = context
                    shadow.addFilter(.shadow(color: .black.opacity(0.35), radius: 24 * unit, y: 9 * unit))
                    shadow.fill(tile, with: .color(.black))
                }
                context.fill(tile, with: gradient(rgb(small ? 0x4a515c : 0x353a42),
                                                  rgb(small ? 0x1b1f25 : 0x0c0e11), 0, 1024))
                var glow = context
                glow.clip(to: tile)
                glow.addFilter(.blur(radius: 46 * unit))
                glow.fill(Path(ellipseIn: rect(232, 530, 560, 220)),
                          with: .color(rgb(0x19d3b0).opacity(small ? 0.55 : 0.5)))
            }

            var foreground = context
            if !header {
                foreground.addFilter(.shadow(color: .black.opacity(0.3), radius: 20 * unit, y: 14 * unit))
            }
            let apex: CGFloat = small ? 276 : 282
            let baseline: CGFloat = small ? 762 : 756
            var letter = Path()
            letter.move(to: point(small ? 280 : 292, baseline))
            letter.addLine(to: point(512, apex))
            letter.addLine(to: point(small ? 744 : 732, baseline))
            foreground.stroke(letter, with: header ? .foreground : gradient(.white, rgb(0xc9d1d8), apex, baseline),
                              style: StrokeStyle(lineWidth: (small ? 120 : 112) * unit, lineCap: .round, lineJoin: .round))
            let pill = small ? rect(272, 520, 480, 192) : rect(314, 540, 396, 152)
            foreground.fill(Capsule().path(in: pill), with: gradient(rgb(0x7bffe0), rgb(0x17c7a2),
                                                                     small ? 520 : 540, small ? 712 : 692))
            guard !header else { return }
            let highlight = Capsule().path(in: pill.insetBy(dx: 2 * unit, dy: 2 * unit))
            context.stroke(highlight, with: gradient(.white.opacity(0.8), .white.opacity(0.05),
                                                     small ? 522 : 542, small ? 710 : 690), lineWidth: 4 * unit)
            let heights: [CGFloat] = small ? [64, 120, 88] : [36, 76, 52, 90, 40]
            for (i, height) in heights.enumerated() {
                let x = (small ? 396 : 417) + CGFloat(i) * (small ? 98 : 42)
                let bar = rect(x, 616 - height / 2, small ? 36 : 22, height)
                context.fill(Capsule().path(in: bar), with: .color(rgb(0x06382e)))
            }

            let rim = Gradient(stops: [
                .init(color: .white.opacity(small ? 0.7 : 0.45), location: 0),
                .init(color: .white.opacity(0.08), location: 0.35),
                .init(color: .white.opacity(0.16), location: 1)
            ])
            context.stroke(tile, with: .linearGradient(rim, startPoint: point(512, 100), endPoint: point(512, 924)),
                           lineWidth: 5 * unit)
        }
        .foregroundStyle(.primary)
        .accessibilityHidden(true)
    }

    private func rgb(_ value: Int) -> Color {
        Color(.sRGB, red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255,
              blue: Double(value & 255) / 255)
    }
}
