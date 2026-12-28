import AppKit
import SwiftUI

/// Compile alongside App/ArriveMark.swift so the same drawing produces
/// the in-app artwork and every resolution of the Finder icon.
@main enum GenerateIcon {
    @MainActor static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        for dimension in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let pixels = CGFloat(dimension * scale)
                let mark = ArriveMark(iconSize: dimension).frame(width: pixels, height: pixels)
                let renderer = ImageRenderer(content: mark)
                guard let image = renderer.cgImage,
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                let name = "icon_\(dimension)x\(dimension)" + (scale == 2 ? "@2x" : "") + ".png"
                try data.write(to: root.appendingPathComponent(name))
            }
        }
    }
}
