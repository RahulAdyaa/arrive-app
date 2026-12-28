import AppKit
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor
struct PeekViewTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "PeekTests-" + UUID().uuidString)!)
    private let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))

    @discardableResult
    private func add(_ title: String, seconds: Double = 10, progress: Double? = nil,
                     eta: Date? = nil, replacing prior: Activity? = nil,
                     state: ActivityState = .running) throws -> Activity {
        let job = Activity(source: "cli", id: prior?.id ?? UUID().uuidString.lowercased(),
                           seq: (prior?.seq ?? 0) + 1, title: title, state: state, progress: progress,
                           eta: eta, startedAt: prior?.startedAt ?? now.addingTimeInterval(-seconds),
                           updatedAt: now.addingTimeInterval(Double(prior?.seq ?? 0)))
        try model.accept(job)
        return job
    }

    @Test func summaryDoesNotRetainHiddenRowsOrRefreshOnHeartbeat() throws {
        defer { model.stop() }
        let first = try add("make", seconds: 5)
        let second = try add("make", seconds: 15)
        #expect(NotchPeek(model: model).waitTitle == "Wait for Both")
        model.toggleJob(first.key)
        #expect(!NotchPeek(model: model).canWait)
        try add("npm", seconds: 25)
        #expect(NotchPeek(model: model).waitTitle == "Wait for 2 Jobs")
        model.toggleJob(first.key)
        try add("cargo", seconds: 50)
        try add("export", seconds: 100)
        let peek = NotchPeek(model: model)
        #expect(peek.rows.map(\.id) == model.visible.prefix(3).map(\.activity.key))
        #expect(peek.rows.map(\.runNumber) == [1, 2, nil])
        #expect(peek.more == 2)
        #expect(peek.waitTitle == "Wait for All 5")
        try add("make", replacing: first)
        #expect(NotchPeek(model: model) == peek)
        model.waitForSelection()
        try add("make", replacing: second, state: .succeeded)
        let group = NotchPeek(model: model)
        #expect(group.group?.label == "1 of 5 ready")
        #expect(group.waitTitle == nil)
        #expect(group.rows[0].spokenLabel(at: now) == "make, Run 1, In wait group, Running, 5s")
        #expect(group.rows[1].value(at: now) == "Ready")
        let current = try #require(model.store.records[first.key]?.activity)
        try add("make", replacing: current, state: .failed)
        let failure = Summary(model)
        #expect(failure.status == .failed)
        #expect(failure.count == "1")
        #expect(failure.label.contains("1 of 5 ready"))
    }

    @Test func logActionsDistinguishFailedRunsWithTheSameTitle() throws {
        defer { model.stop() }
        let first = try add("make", state: .failed)
        #expect(NotchPeek(model: model).rows.first?.viewLogLabel == "View log for make")

        let second = try add("make", state: .failed)
        let rows = NotchPeek(model: model).rows
        #expect(rows.first { $0.id == first.key }?.viewLogLabel == "View log for make, Run 1")
        #expect(rows.first { $0.id == second.key }?.viewLogLabel == "View log for make, Run 2")
    }

    @Test func liveTimingFallsBackWhenETAExpiresAndStopsWhenLost() throws {
        defer { model.stop() }
        let start = try add("make", seconds: 252)
        var row = try #require(NotchPeek(model: model).rows.first)
        #expect(row.value(at: now) == "4m 12s")
        let measured = try add("make", progress: 0.62, eta: now.addingTimeInterval(180), replacing: start)
        row = try #require(NotchPeek(model: model).rows.first)
        #expect(row.value(at: now) == "~3m left")
        #expect(row.value(at: now.addingTimeInterval(180)) == "62%")
        var awake: TimeInterval = 0
        let quiet = HubModel(defaults: UserDefaults(suiteName: "Lost-" + UUID().uuidString)!, clock: { awake })
        defer { quiet.stop() }
        try quiet.accept(measured)
        awake = 30
        quiet.tick()
        row = try #require(NotchPeek(model: quiet).rows.first)
        #expect(row.eta == nil)
        #expect(row.value(at: now) == "Updates lost")
        #expect(row.spokenLabel(at: now) == "make, Updates lost, 62% last seen")
    }

    @Test func sharedDescriptionsDistinguishAutomaticAndWrappedJobs() throws {
        defer { model.stop() }
        let wrapped = try add("make", seconds: 15)
        let automatic = Activity(source: "cli.zsh", id: UUID().uuidString.lowercased(), seq: 1,
                                 title: "make", state: .running, progress: 0.62,
                                 eta: now.addingTimeInterval(75),
                                 startedAt: now.addingTimeInterval(-10), updatedAt: now)
        try model.accept(automatic)
        model.toggleJob(automatic.key)
        #expect(model.selected == [wrapped.key])
        let rows = NotchPeek(model: model).rows
        let first = try #require(rows.first { $0.id == automatic.key })
        #expect(first.detailParts(at: now) == ["Running", "62%", "~1m 15s left", "zsh"])
        #expect(first.spokenLabel(at: now) == "make, Run 2, Running, 62%, ~1m 15s left, zsh")
        #expect(first.spokenLabel(at: now.addingTimeInterval(75)) == "make, Run 2, Running, 62%, 1m 25s, zsh")
        #expect(rows.first { $0.id == wrapped.key }?.spokenLabel(at: now) == "make, Run 1, Running, 15s")

        model.toggleJob(automatic.key)
        model.waitForSelection()
        try add("make", replacing: wrapped, state: .succeeded)
        let details = model.visible.map { JobPresentation($0, model: model) }
        #expect(NotchPeek(model: model).rows == details)
        #expect(details.first { $0.id == wrapped.key }?.spokenLabel(at: now.addingTimeInterval(30))
                == "make, Run 1, In wait group, Ready, 16s")
        #expect(details.first { $0.id == automatic.key }?.spokenLabel(at: now)
                == "make, Run 2, In wait group, Running, 62%, ~1m 15s left, zsh")
    }

    @Test func cardHeightTracksVisibleRowsWithoutGrowingForOverflowOrGrouping() throws {
        defer { model.stop() }
        #expect(NotchPeek(model: model).height == 94)
        for count in 1...5 {
            try add("job \(count)")
            let peek = NotchPeek(model: model)
            #expect(peek.rows.count == min(count, 3))
            #expect(peek.more == max(0, count - 3))
            #expect(peek.height == [94, 118, 134, 134, 134][count - 1])
            if count >= 2 {
                model.waitForSelection()
                let grouped = NotchPeek(model: model)
                #expect(grouped.group?.total == count)
                #expect(grouped.height == peek.height)
                model.dismissGroup()
            }
        }
    }

    @Test func outlineKeepsMenuSlotsClearAndHonorsReducedMotion() {
        let size = CGSize(width: 185, height: 32)
        let bounds = CGRect(x: 0, y: 0, width: 494, height: 182)
        let compact = NotchOutline(camera: size, offset: 0, platformWidth: 470, progress: 0, depth: 0)
        let expanded = NotchOutline(camera: size, offset: 0, platformWidth: 470, progress: 1, depth: 134)
            .path(in: bounds)
        #expect(compact.path(in: bounds).boundingRect == CGRect(x: 154.5, y: 0, width: 185, height: 32))
        #expect(!compact.path(in: bounds).contains(CGPoint(x: bounds.midX, y: 33)))
        #expect(expanded.boundingRect == CGRect(x: 12, y: 0, width: 470, height: 166))
        #expect(expanded.contains(CGPoint(x: 30, y: 90)))
        #expect(!expanded.contains(CGPoint(x: 25, y: 165)))
        // The left body edge is x=24. With a 24 pt lower radius the
        // curve intersects y=162 at about x=34.73, mirrored on the right.
        for x: CGFloat in [34, bounds.width - 34] {
            #expect(!expanded.contains(CGPoint(x: x, y: 162)))
        }
        // Sample a full point inside the curve to avoid path flattening tolerance.
        for x: CGFloat in [36, bounds.width - 36] {
            #expect(expanded.contains(CGPoint(x: x, y: 162)))
        }
        #expect(NotchMotion.fadeDuration == 0.2)
    }

    @Test func renderCompactAndPeekStates() throws {
        _ = NSApplication.shared
        defer { model.stop() }
        let first = try add("make", seconds: 252)
        func render(_ name: String, _ peek: NotchPeek?, width: CGFloat = 185, reduced: Bool = false) throws {
            let content = NotchButton.Content()
            let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
            let left = CGRect(x: 0, y: 950, width: (1512 - width) / 2, height: 32)
            let right = left.offsetBy(dx: left.width + width, dy: 0)
            let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
            content.summary = Summary(model)
            content.placement = placement
            content.snapshot = peek ?? NotchPeek(model: model)
            content.isOpen = peek != nil
            content.reduceMotion = reduced
            let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
            host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
            host.synchronize()
            host.layoutSubtreeIfNeeded()
            #expect(host.bounds.size == placement.windowFrame.size)
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if peek == nil {
                // Scan the alpha channel including all four edges. The host
                // is deliberately much larger than the hardware cutout.
                let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
                let camera = CGRect(x: (host.bounds.midX - width / 2) * scale, y: 0,
                                    width: width * scale, height: placement.frame.height * scale)
                    // With one pixel per point, the edges are in the middle of a pixel.
                    .integral
                let bytes = try #require(bitmap.bitmapData)
                try #require(bitmap.bitsPerSample == 8 && bitmap.samplesPerPixel == 4 && bitmap.hasAlpha)
                let alpha = bitmap.bitmapFormat.contains(.alphaFirst) ? 0 : 3
                var outside = 0, inside = 0
                for y in 0..<bitmap.pixelsHigh {
                    let row = bytes.advanced(by: y * bitmap.bytesPerRow)
                    for x in 0..<bitmap.pixelsWide where row[4 * x + alpha] != 0 {
                        if camera.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) { inside += 1 }
                        else { outside += 1 }
                    }
                }
                print("Resting mask", name, "visible pixels", inside, "outside camera", outside)
                #expect(inside > 0 && outside == 0)
            }
            if let folder = ProcessInfo.processInfo.environment["ARRIVE_TEST_RENDERS"] {
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("peek-" + name + ".png"))
            }
        }
        try render("compact", nil)
        try render("reduced-compact", nil, reduced: true)
        try render("compact-narrow", nil, width: 170)
        try add("download.zip", seconds: 300, progress: 0.62)
        try render("two", NotchPeek(model: model))
        try render("two-narrow", NotchPeek(model: model), width: 170)
        model.waitForSelection()
        try add("make", replacing: first, state: .succeeded)
        try add("npm", seconds: 150)
        try add("npm", seconds: 220)
        try add("cargo", seconds: 230)
        try render("group", NotchPeek(model: model))
        try render("half", nil)
        try render("group-narrow", NotchPeek(model: model), width: 170)
        model.dismissGroup()
        try render("reduced", NotchPeek(model: model), reduced: true)
    }
}
