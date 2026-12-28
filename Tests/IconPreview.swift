// Usage: swift Tests/IconPreview.swift .build/q15.2/Arrive.app <preview-directory>
// Read the icon named by the actual bundle, including its Retina versions.
import AppKit

let fm = FileManager.default
let bundle = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let contents = bundle.appendingPathComponent("Contents")
let info = try PropertyListSerialization.propertyList(
    from: Data(contentsOf: contents.appendingPathComponent("Info.plist")), format: nil) as! [String: Any]
precondition(info["CFBundleIconFile"] as? String == "Arrive")
let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
defer { try? fm.removeItem(at: scratch) }
let unpack = Process()
unpack.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
unpack.arguments = ["-c", "iconset", contents.appendingPathComponent("Resources/Arrive.icns").path,
                    "-o", scratch.path]
try unpack.run()
unpack.waitUntilExit()
precondition(unpack.terminationStatus == 0, "Cannot unpack bundled icon")
try fm.createDirectory(at: output, withIntermediateDirectories: true)

func check(_ dimension: Int, scale: Int) throws -> CGImage {
    let name = "icon_\(dimension)x\(dimension)" + (scale == 2 ? "@2x" : "") + ".png"
    let image = NSBitmapImageRep(data: try Data(contentsOf: scratch.appendingPathComponent(name)))!
    let pixels = dimension * scale
    precondition(image.pixelsWide == pixels && image.pixelsHigh == pixels, name)
    func sample(_ x: Int, _ y: Int) -> NSColor {
        image.colorAt(x: pixels * x / 1024, y: pixels * y / 1024)!
    }
    precondition(sample(0, 0).alphaComponent < 0.03, "Missing transparent margin in \(name)")
    precondition(sample(512, 282).redComponent > 0.9, "Missing A in \(name)")
    let mint = sample(365, 616)
    precondition(mint.greenComponent > 0.75 && mint.greenComponent - mint.redComponent > 0.4,
                 "Missing mint crossbar in \(name)")
    // A bar is less than one pixel wide at 16 px. Count runs of dark
    // pixels at the centre of the crossbar at every larger resolution.
    if pixels >= 32 {
        var bars = 0
        var previous = false
        for x in (pixels * 360 / 1024)...(pixels * 664 / 1024) {
            let dark = image.colorAt(x: x, y: pixels * 616 / 1024)!.greenComponent < 0.7
            if dark && !previous { bars += 1 }
            previous = dark
        }
        precondition(bars == (dimension <= 32 ? 3 : 5), "Unexpected bar count \(bars) in \(name)")
    }
    return image.cgImage!
}

for scale in [1, 2] {
    var images = [Int: CGImage]()
    for dimension in [16, 32, 128, 256, 512] {
        images[dimension] = try check(dimension, scale: scale)
    }
    for dark in [false, true] {
        let surface = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 752 * scale, pixelsHigh: 560 * scale,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: surface)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.setFillColor(gray: dark ? 0.11 : 0.96, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 752, height: 560))
        let ink: NSColor = dark ? .white : .black
        func label(_ text: String, x: CGFloat, y: CGFloat, heading: Bool = false) {
            let string = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: heading ? 18 : 13, weight: heading ? .semibold : .medium),
                .foregroundColor: heading ? ink : ink.withAlphaComponent(0.7)
            ])
            string.draw(at: CGPoint(x: (x - string.size().width / 2).rounded(), y: y))
        }
        label("Arrive  ·  \(scale)×", x: 112, y: 502, heading: true)
        for (points, x, y) in [(16, 112, 415), (32, 112, 300), (128, 112, 132), (512, 480, 288)] {
            ctx.draw(images[points]!, in: CGRect(x: x - points / 2, y: y - points / 2,
                                                 width: points, height: points))
            label("\(points) pt", x: CGFloat(x), y: CGFloat(y - points / 2 - 26))
        }
        NSGraphicsContext.restoreGraphicsState()
        let filename = "icon-\(dark ? "dark" : "light")-\(scale)x.png"
        try surface.representation(using: .png, properties: [:])!
            .write(to: output.appendingPathComponent(filename), options: .withoutOverwriting)
    }
}
print("Verified all ten bundled icons and wrote light and dark previews at both display scales.")
