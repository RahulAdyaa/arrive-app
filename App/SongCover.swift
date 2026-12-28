import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A small copy of the picture a player gives to macOS, and the one colour
/// the wave takes from it. Kept in memory only, never saved, logged or sent.
struct SongCover: Equatable, @unchecked Sendable {
    /// Twice the size of the largest card icon, with room for wide pictures.
    static let maximumSize = 132
    static let white = 0xEBEBF0

    let image: CGImage
    /// sRGB, 0xRRGGBB. At least 5:1 on the black notch.
    let color: Int
    /// The size the player sent, in pixels.
    let original: CGSize
    /// Recognizes the same picture arriving again under another title.
    let fingerprint: SHA256.Digest

    static func == (first: Self, other: Self) -> Bool { first.image === other.image }

    /// Slow for a large picture. Call away from the main thread.
    init?(data: Data) {
        let plain = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, plain),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }), type.conforms(to: .image),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, plain) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = facts[kCGImagePropertyPixelHeight] as? Int, height > 0,
              // A tiny file can claim a picture that fills the memory.
              max(width, height) <= 8192, width * height <= 40_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Self.maximumSize
              ] as CFDictionary),
              let color = Self.color(of: image) else { return nil }
        self.image = image
        self.color = color
        original = CGSize(width: width, height: height)
        fingerprint = SHA256.hash(data: data)
    }

    /// The strongest of 24 hues in the visible square, made readable on black.
    private static func color(of image: CGImage) -> Int? {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            let scale = CGFloat(side) / CGFloat(min(image.width, image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.draw(image, in: CGRect(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2,
                                           width: size.width, height: size.height))
            return true
        }
        guard drawn else { return nil }

        var groups = [(weight: Double, sum: SIMD3<Double>)](repeating: (0, .zero), count: 24)
        var colored = 0
        for start in stride(from: 0, to: pixels.count, by: 4) where pixels[start + 3] >= 128 {
            let raw = SIMD3(Double(pixels[start]), Double(pixels[start + 1]), Double(pixels[start + 2]))
            let rgb = (raw / Double(pixels[start + 3])).clamped(lowerBound: .zero, upperBound: .one)
            let strength = rgb.max() - rgb.min()
            guard strength >= 0.1 else { continue }
            colored += 1
            let sector: Double
            if rgb.x == rgb.max() { sector = (rgb.y - rgb.z) / strength }
            else if rgb.y == rgb.max() { sector = 2 + (rgb.z - rgb.x) / strength }
            else { sector = 4 + (rgb.x - rgb.y) / strength }
            let group = Int((sector + 6) * 4) % 24
            // Squared, so a cream background doesn't outvote the subject.
            groups[group].weight += strength * strength
            groups[group].sum += rgb * strength * strength
        }
        guard colored * 25 >= side * side, let best = groups.max(by: { $0.weight < $1.weight }) else { return white }
        return readable(best.sum / best.weight)
    }

    // Brightness first, then white. Both keep the hue.
    private static func readable(_ rgb: SIMD3<Double>) -> Int {
        let brightest = rgb / rgb.max()
        for step in 0...200 {
            let amount = Double(step % 101) / 100
            let next = step <= 100 ? rgb + (brightest - rgb) * amount : brightest + (.one - brightest) * (amount + 0.01)
            let bytes = (next * 255).rounded(.toNearestOrAwayFromZero)
            if contrastOnBlack(bytes / 255) >= 5 {
                return Int(bytes.x) << 16 | Int(bytes.y) << 8 | Int(bytes.z)
            }
        }
        return white
    }

    private static func contrastOnBlack(_ rgb: SIMD3<Double>) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return (0.2126 * linear(rgb.x) + 0.7152 * linear(rgb.y) + 0.0722 * linear(rgb.z) + 0.05) / 0.05
    }
}
