import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Arrive

/// Generated pictures only. No real song's cover belongs in the repository.
enum MadeUpCover {
    static func rgb(_ value: Int, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: alpha)
    }

    static func data(width: Int = 400, height: Int = 400, type: UTType = .png,
                     _ draw: (CGContext, CGRect) -> Void) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(context, CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, context.makeImage()!, nil)
        CGImageDestinationFinalize(output)
        return data as Data
    }

    static func plain(_ color: Int, width: Int = 400, height: Int = 400, type: UTType = .png) -> Data {
        data(width: width, height: height, type: type) { $0.setFillColor(rgb(color)); $0.fill($1) }
    }

    static let sunset = data {
        $0.setFillColor(rgb(0xF07A3C)); $0.fill($1)
        $0.setFillColor(rgb(0x3A1140)); $0.fill(CGRect(x: 0, y: 0, width: 400, height: 110))
        $0.setFillColor(rgb(0xFFD98A)); $0.fillEllipse(in: CGRect(x: 130, y: 150, width: 140, height: 140))
    }
    static let leaf = data {
        $0.setFillColor(rgb(0xEFE6D2)); $0.fill($1)
        $0.setFillColor(rgb(0x1F7A55)); $0.fillEllipse(in: CGRect(x: 70, y: 150, width: 260, height: 180))
        $0.setFillColor(rgb(0xE8834A)); $0.fillEllipse(in: CGRect(x: 180, y: 60, width: 80, height: 80))
    }
    static let night = data {
        $0.setFillColor(rgb(0x0A1030)); $0.fill($1)
        $0.setFillColor(rgb(0x173A86)); $0.fill(CGRect(x: 0, y: 0, width: 400, height: 130))
        $0.setFillColor(rgb(0xE8ECF5)); $0.fillEllipse(in: CGRect(x: 270, y: 280, width: 60, height: 60))
    }
    static let ring = data {
        $0.setFillColor(rgb(0x050505)); $0.fill($1)
        $0.setStrokeColor(rgb(0xD0121F)); $0.setLineWidth(22)
        $0.strokeEllipse(in: CGRect(x: 90, y: 90, width: 220, height: 220))
    }
    static let mono = data { context, _ in
        for y in 0..<400 {
            context.setFillColor(gray: CGFloat(y) / 400, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 400, height: 1))
        }
        context.setFillColor(gray: 0.05, alpha: 1)
        context.fillEllipse(in: CGRect(x: 130, y: 160, width: 140, height: 140))
    }
    /// A bright subject in the middle of a wide, dark video frame.
    static let video = data(width: 1280, height: 720, type: .jpeg) {
        $0.setFillColor(rgb(0x101014)); $0.fill($1)
        $0.setFillColor(rgb(0x20B8C8)); $0.fill(CGRect(x: 400, y: 120, width: 480, height: 480))
        $0.setFillColor(rgb(0xFFFFFF)); $0.fillEllipse(in: CGRect(x: 560, y: 280, width: 160, height: 160))
    }
}

struct SongCoverTests {
    private func hue(_ rgb: Int) -> CGFloat {
        NSColor(cgColor: MadeUpCover.rgb(rgb))!.usingColorSpace(.sRGB)!.hueComponent * 360
    }

    private func near(_ rgb: Int, _ degrees: CGFloat, within: CGFloat = 10) -> Bool {
        let distance = abs(hue(rgb) - degrees)
        return min(distance, 360 - distance) <= within
    }

    /// WCAG contrast on black, computed separately from the app.
    private func contrast(_ rgb: Int) -> Double {
        let parts = [16, 8, 0].map { shift -> Double in
            let value = Double((rgb >> shift) & 255) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return (0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2] + 0.05) / 0.05
    }

    @Test func oneReadableColorComesFromTheCover() throws {
        let hues: [(String, Data, CGFloat)] = [
            ("sunset", MadeUpCover.sunset, 21), ("leaf", MadeUpCover.leaf, 156),
            ("night", MadeUpCover.night, 222), ("ring", MadeUpCover.ring, 356),
            ("navy", MadeUpCover.plain(0x060A2A), 233), ("pale", MadeUpCover.plain(0xF6CDD8), 344),
            ("video", MadeUpCover.video, 186)
        ]
        for (name, data, expected) in hues {
            let cover = try #require(SongCover(data: data), "\(name)")
            #expect(near(cover.color, expected), "\(name) \(String(cover.color, radix: 16)) \(hue(cover.color))")
            #expect(contrast(cover.color) >= 5, "\(name) \(contrast(cover.color))")
        }
        // A colour that is already readable stays exactly as it is.
        #expect(try #require(SongCover(data: MadeUpCover.plain(0xE07B39))).color == 0xE07B39)
    }

    @Test func strongestOfTwoColorsWinsWithoutMixing() throws {
        func split(_ left: Int, _ right: Int, at x: CGFloat) throws -> Int {
            try #require(SongCover(data: MadeUpCover.data {
                $0.setFillColor(MadeUpCover.rgb(right)); $0.fill($1)
                $0.setFillColor(MadeUpCover.rgb(left)); $0.fill(CGRect(x: 0, y: 0, width: x, height: 400))
            })).color
        }
        #expect(near(try split(0xE02020, 0x20C040, at: 260), 0))
        #expect(near(try split(0xE02020, 0x20C040, at: 140), 134))
        // A smaller vivid area beats a larger dull one.
        #expect(near(try split(0xF01818, 0x5A6A66, at: 150), 0))
    }

    @Test func coversWithoutColorUseWhite() throws {
        let accent = MadeUpCover.data {
            $0.setFillColor(gray: 0.9, alpha: 1); $0.fill($1)
            $0.setFillColor(MadeUpCover.rgb(0xE02020)); $0.fill(CGRect(x: 180, y: 180, width: 40, height: 40))
        }
        let clear = MadeUpCover.data { _, _ in }
        let hidden = MadeUpCover.data {
            $0.setFillColor(MadeUpCover.rgb(0xE02020, alpha: 0.2)); $0.fill($1)
        }
        for data in [MadeUpCover.mono, MadeUpCover.plain(0x000000), MadeUpCover.plain(0xFFFFFF),
                     accent, clear, hidden] {
            #expect(try #require(SongCover(data: data)).color == 0xEBEBF0)
        }
        // Transparent surroundings don't hide the colour of the picture.
        let logo = MadeUpCover.data { context, _ in
            context.setFillColor(MadeUpCover.rgb(0x2C8DF0))
            context.fillEllipse(in: CGRect(x: 100, y: 100, width: 200, height: 200))
        }
        #expect(near(try #require(SongCover(data: logo)).color, 210))
    }

    @Test func picturesShrinkAndAnythingElseIsRejected() throws {
        let large = try #require(SongCover(data: MadeUpCover.plain(0xE07B39, width: 3000, height: 3000, type: .jpeg)))
        #expect(large.image.width == 132 && large.image.height == 132)
        let wide = try #require(SongCover(data: MadeUpCover.video))
        #expect(wide.image.width == 132 && (73...75).contains(wide.image.height))
        let small = try #require(SongCover(data: MadeUpCover.plain(0xE07B39, width: 64, height: 64)))
        #expect(small.image.width == 64)

        let png = MadeUpCover.sunset
        let pdf = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 200, height: 200)
        let context = try #require(CGContext(consumer: CGDataConsumer(data: pdf)!, mediaBox: &page, nil))
        context.beginPDFPage(nil); context.fill(page); context.endPDFPage(); context.closePDF()
        // A tiny file can claim an enormous picture.
        let bomb = MadeUpCover.plain(0x202020, width: 12_000, height: 9000)
        #expect(bomb.count < 4_194_304)
        for data in [Data(), Data("not a picture".utf8), png.prefix(60), pdf as Data, bomb] {
            #expect(SongCover(data: data) == nil)
        }
    }
}
