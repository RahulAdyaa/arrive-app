import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// Test the real hover stack in a private, offscreen panel. The camera and
/// backing scale are fixed so this also runs on a Mac without a notch.
@MainActor
struct PeekCardRenderTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func renderHoverCards() throws {
        _ = NSApplication.shared
        let suite = "HoverCards-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, clock: { 0 })
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + suite))
        model.paths = paths
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: paths.directory)
        }

        @discardableResult
        func add(_ title: String, seconds: Double, progress: Double? = nil,
                 state: ActivityState = .running, replacing prior: Activity? = nil) throws -> Activity {
            let job = Activity(source: "cli", id: prior?.id ?? UUID().uuidString.lowercased(),
                               seq: (prior?.seq ?? 0) + 1, title: title, state: state, progress: progress,
                               eta: progress == nil ? nil : now.addingTimeInterval(90),
                               startedAt: prior?.startedAt ?? now.addingTimeInterval(-seconds), updatedAt: now)
            if state == .failed {
                let url = paths.directory.appendingPathComponent("stderr-\(job.id).txt")
                try Data("Build fixture failed".utf8).write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                #expect(ErrorTail.isAvailable(id: job.id, paths: paths))
            }
            let applied = try model.accept(job)
            try #require(applied)
            return job
        }

        func capture(_ count: Int, grouped: Bool = false) throws {
            let peek = NotchPeek(model: model)
            #expect(peek.rows.count == min(3, count))
            #expect(peek.more == max(0, count - 3))
            if count == 5 {
                #expect(peek.headerCounts.map(\.label) == ["1 failed", "2 running"])
                #expect(peek.counts.map(\.label) == ["1 failed", "2 running", "2 done"])
            }
            if grouped {
                #expect(peek.group?.ready == 1 && peek.group?.total == 2)
                #expect(peek.group?.alertsOn == model.groupAlertsOn)
            } else {
                #expect(peek.group == nil)
            }
            for dark in [false, true] {
                let groupSuffix = grouped ? (model.groupAlertsOn ? "-group" : "-group-muted") : ""
                let name = "hover-\(count)" + groupSuffix + (dark ? "-dark" : "-light")
                try render(peek, summary: Summary(model), dark: dark, name: name)
            }
        }

        try capture(0)
        try add("Video export", seconds: 194, progress: 0.62)
        try capture(1)
        let tests = try add("npm test", seconds: 252)
        model.waitForSelection()
        try add("npm test", seconds: 252, state: .succeeded, replacing: tests)
        let build = try add("Build app", seconds: 38)
        try capture(3, grouped: true)
        model.toggleGroupAlerts()
        try capture(3, grouped: true)
        model.dismissGroup()
        try capture(3)

        model.waitForSelection()
        try add("Build app", seconds: 38, state: .succeeded, replacing: build)
        try add("Assets.zip", seconds: 87, progress: 0.34)
        try add("make", seconds: 68, state: .failed)
        try capture(5, grouped: true)
        model.dismissGroup()
        try capture(5)
    }

    func render(_ peek: NotchPeek, summary: Summary, dark: Bool, name: String,
                date: Date? = nil, outputKey: String = "ARRIVE_TEST_Q2") throws {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 950, width: (display.width - 185) / 2, height: 32)
        let right = left.offsetBy(dx: left.width + 185, dy: 0)
        let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
        let content = NotchButton.Content()
        content.placement = placement
        content.summary = summary
        content.snapshot = peek
        content.displayDate = date ?? now
        content.isOpen = true
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.setContentSize(placement.windowFrame.size)
        host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
        panel.contentView = host
        defer { panel.contentView = nil }
        host.synchronize()
        host.layoutSubtreeIfNeeded()

        let shape = try #require(host.presentedPath)
        let rect = shape.boundingBoxOfPath
        #expect(rect.width == (peek.layout.musicOnly ? 360 : 470))
        #expect(rect.minY == 0 && rect.height == 32 + peek.height)
        if peek.layout.music != .none { #expect(peek.height <= NotchPeek.maximumHeight) }
        else if !peek.playbackHelp.isEmpty { #expect(rect.height <= 166) }
        else if peek.rows.count == 3 { #expect(rect.height == 166) }
        else { #expect(rect.height < 166) }

        let scale: CGFloat = 2
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(scale * host.bounds.width), pixelsHigh: Int(scale * host.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: image)

        // Check the full, uncropped panel. Exempt a single antialiased pixel
        // along the outline. The camera must remain entirely opaque black.
        let bytes = try #require(image.bitmapData)
        let camera = placement.frame.offsetBy(dx: -placement.windowFrame.minX, dy: -placement.frame.minY)
        let edge = shape.copy(strokingWithWidth: 2 / scale, lineCap: .round, lineJoin: .round, miterLimit: 1)
        let center = rect.insetBy(dx: 36, dy: 0)
        var outside = 0, cameraErrors = 0, brand = 0, counts = 0, jobs = 0, wait = 0
        var firstCountY = image.pixelsHigh, lastCountY = -1, overflowInk = 0
        let cardBottom = 32 + NotchPeek.top + peek.cardHeight
        for y in 0..<image.pixelsHigh {
            let row = bytes.advanced(by: y * image.bytesPerRow)
            for x in 0..<image.pixelsWide {
                let point = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                let alpha = row[x * 4 + 3]
                let light = max(row[x * 4], row[x * 4 + 1], row[x * 4 + 2])
                if camera.contains(point) && (light > 1 || alpha != 255) { cameraErrors += 1 }
                if alpha == 0 { continue }
                if !center.contains(point) && !shape.contains(point) && !edge.contains(point) { outside += 1 }
                guard light > 60 else { continue }
                if point.y < camera.maxY {
                    if point.x < camera.minX { brand += 1 }
                    if point.x >= camera.maxX {
                        counts += 1
                        firstCountY = min(firstCountY, y)
                        lastCountY = max(lastCountY, y)
                    }
                } else if point.x < rect.minX + rect.width * 0.57 {
                    jobs += 1
                    if point.y > cardBottom - 15 && point.y < cardBottom { overflowInk += 1 }
                } else {
                    wait += 1
                }
            }
        }
        // A 10 pt single line fits inside 14 pt, including descenders and antialiasing.
        let countHeight = CGFloat(max(0, lastCountY - firstCountY + 1)) / scale
        #expect(countHeight <= 14)
        if peek.layout.more && peek.more > 0 { #expect(overflowInk > 0) }
        print("\(outputKey) \(name) \(rect.size), outside \(outside), camera errors \(cameraErrors), count height \(countHeight) pt")
        #expect(outside == 0 && cameraErrors == 0)
        // With only music the band beside the camera stays black.
        #expect((brand > 0) == !peek.layout.musicOnly)
        if !peek.headerCounts.isEmpty && !peek.layout.musicOnly { #expect(counts > 0) }
        else { #expect(counts == 0) }
        if !peek.rows.isEmpty || peek.player != nil { #expect(jobs > 0) }
        if peek.canWait || peek.group != nil || peek.player?.isSong == true { #expect(wait > 0) }

        if let directory = ProcessInfo.processInfo.environment[outputKey] {
            try #require(directory.hasPrefix("/"))
            let folder = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let crop = CGRect(x: (rect.minX - 8) * scale, y: 0,
                              width: (rect.width + 16) * scale, height: (rect.height + 8) * scale)
            let cg = try #require(image.cgImage?.cropping(to: crop))
            let png = try #require(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
        }
    }
}
