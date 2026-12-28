import AppKit
import SwiftUI
import Testing
@testable import Arrive

@MainActor final class FileShelfTests {
    private let folder = URL(fileURLWithPath: "/private/tmp/FileShelf-" + UUID().uuidString)
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func make(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    private func board(_ items: [NSPasteboardWriting]) -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        board.writeObjects(items)
        return board
    }

    @Test func keepsReferencesNewestFirstWithoutTouchingTheFiles() throws {
        let shelf = FileShelf()
        let a = try make("a.txt"), b = try make("b.txt")
        #expect(shelf.add([a, b]) == 2)
        #expect(shelf.files.map(\.name) == ["a.txt", "b.txt"])
        // The same file again only moves to the front.
        #expect(shelf.add([b]) == 1)
        #expect(shelf.files.map(\.name) == ["b.txt", "a.txt"])
        shelf.remove(shelf.files[0].id)
        shelf.clear()
        #expect(shelf.files.isEmpty)
        #expect(try String(contentsOf: a, encoding: .utf8) == "a.txt" && FileManager.default.fileExists(atPath: b.path))
    }

    @Test func holdsTwentyAndRefusesWhatIsNotAFile() throws {
        let shelf = FileShelf()
        let many = try (1...23).map { try make("\($0).txt") }
        #expect(shelf.add(many) == 20 && shelf.files.count == 20)
        #expect(shelf.add([URL(string: "https://example.com/a.txt")!, folder.appendingPathComponent("gone.txt")]) == 0)
        #expect(shelf.files.count == 20 && shelf.files[0].name == "1.txt")
        // A full shelf still takes a new file and drops the oldest one.
        #expect(shelf.add([try make("new.txt")]) == 1)
        #expect(shelf.files.count == 20 && shelf.files[0].name == "new.txt" && shelf.files.last?.name == "19.txt")
    }

    @Test func followsARenameAndMarksADeletedFile() throws {
        let shelf = FileShelf()
        let a = try make("draft.txt"), b = try make("other.txt")
        shelf.add([a, b])
        let renamed = folder.appendingPathComponent("final.txt")
        try FileManager.default.moveItem(at: a, to: renamed)
        try FileManager.default.removeItem(at: b)
        shelf.refresh()
        #expect(shelf.files.map(\.name) == ["final.txt", "other.txt"])
        #expect(shelf.files.map(\.missing) == [false, true])
        #expect(shelf.draggable(shelf.files).map(\.path) == [renamed.path])
    }

    @Test func aDropNeverAsksForAMove() throws {
        let shelf = FileShelf()
        let view = ShelfDropView(shelf: shelf)
        let files = board([try make("a.txt") as NSURL, try make("b.txt") as NSURL])
        defer { files.releaseGlobally() }
        #expect(view.operation(for: files, allowed: [.copy, .move, .link]) == .copy)
        #expect(view.operation(for: files, allowed: [.link, .move]) == .link)
        #expect(view.operation(for: files, allowed: [.move, .delete]) == [])
        #expect(view.take(files) && shelf.files.count == 2)
        let text = board(["just text" as NSString])
        defer { text.releaseGlobally() }
        #expect(view.operation(for: text, allowed: .copy) == [] && !view.take(text) && shelf.files.count == 2)
        let link = board([NSURL(string: "https://example.com")!])
        defer { link.releaseGlobally() }
        #expect(!view.take(link))
    }

    @Test func theDropAreaShowsOnlyForFilesNearTheCamera() throws {
        let defaults = try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString))
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        let place = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                                left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                                right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        let drag = NSPasteboard.withUniqueName()
        defer { drag.releaseGlobally() }
        var pressed = true
        let drop = ShelfDrop(model: model, board: drag, placement: { place }, pressed: { pressed }, orderFront: false, reduceMotion: { false })
        let near = CGPoint(x: 756, y: 900), far = CGPoint(x: 200, y: 300)
        // On from the start. Nobody has to find a switch first.
        drop.sync()
        #expect(drop.isListening)
        // Moving a window or selecting text leaves the drag clipboard alone.
        drop.dragged(at: near)
        #expect(!drop.isOpen)
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: far)
        #expect(!drop.isOpen)
        drop.dragged(at: near)
        #expect(drop.isOpen && !drop.panel.ignoresMouseEvents)
        #expect(drop.panel.frame.contains(CGPoint(x: 756, y: 940)) && drop.panel.frame.width < 400)
        pressed = false
        drop.check()
        #expect(!drop.isOpen && drop.panel.ignoresMouseEvents)
        // The next plain drag must not reuse the old files.
        pressed = true
        drop.mouseDown()
        drop.dragged(at: near)
        #expect(!drop.isOpen)
        drag.clearContents()
        drag.writeObjects(["text" as NSString])
        drop.dragged(at: near)
        #expect(!drop.isOpen)
        model.toggleShelf()
        drop.sync()
        #expect(!drop.isListening)
    }

    private func drop(_ drag: NSPasteboard, _ model: HubModel) throws -> ShelfDrop {
        let place = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                                left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                                right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        let drop = ShelfDrop(model: model, board: drag, placement: { place }, pressed: { true }, orderFront: false, reduceMotion: { false })
        drop.sync()
        return drop
    }

    @Test func aWindowDraggedAfterAFileElsewhereOpensNothing() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        let drop = try drop(drag, model)
        drop.mouseDown()
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: CGPoint(x: 200, y: 300))
        // The file was dropped in another app. The clipboard still holds it.
        drop.mouseDown()
        drop.dragged(at: CGPoint(x: 756, y: 900))
        #expect(!drop.isOpen)
    }

    @Test func aSecondFileRightAfterTheFirstIsTaken() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        let drop = try drop(drag, model)
        for name in ["a.txt", "b.txt"] {
            drop.mouseDown()
            drag.clearContents()
            drag.writeObjects([try make(name) as NSURL])
            drop.dragged(at: CGPoint(x: 756, y: 900))
            #expect(drop.isOpen)
            // "Kept" is still showing when the next drag begins, then it closes.
            if name == "b.txt" {
                drop.close()
                drop.dragged(at: CGPoint(x: 756, y: 900))
                #expect(drop.isOpen)
            }
        }
    }

    @Test(.enabled(if: GlassLook.available)) func theGlassIsReadyBeforeAFileArrives() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        var place = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                                left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                                right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        var look = GlassLook.pick(available: true, solid: false, contrast: false)
        let drop = ShelfDrop(model: model, board: drag, placement: { place }, pressed: { true }, orderFront: false, look: { look }, reduceMotion: { false })
        defer { drop.close(animated: false) }
        let near = CGPoint(x: 756, y: 900), far = CGPoint(x: 200, y: 300)
        func begin(_ object: NSPasteboardWriting, _ point: CGPoint) {
            drop.mouseDown()
            drag.clearContents()
            drag.writeObjects([object])
            drop.dragged(at: point)
        }
        // A window, and text: nothing is built, wherever they are dragged.
        drop.mouseDown()
        drop.dragged(at: far)
        begin("text" as NSString, far)
        drop.dragged(at: near)
        #expect(drop.view.glass == nil && !drop.isOpen)
        // A drag may be counted before its file is there.
        drop.mouseDown()
        drag.clearContents()
        drop.dragged(at: far)
        #expect(drop.view.glass == nil)
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: far)
        let glass = try #require(drop.view.glass)
        #expect(!drop.isOpen && !drop.panel.isVisible && drop.panel.ignoresMouseEvents)
        drop.dragged(at: near)
        #expect(drop.isOpen && drop.view.glass === glass)
        drop.close(animated: false)
        #expect(drop.view.glass === glass)
        // Another look or display since then: the glass follows.
        look = .pick(available: true, solid: false, contrast: true)
        place = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1800, height: 1169), safeTop: 38,
                                            left: CGRect(x: 0, y: 1131, width: 790, height: 38),
                                            right: CGRect(x: 1010, y: 1131, width: 790, height: 38)))
        begin(try make("a.txt") as NSURL, CGPoint(x: 900, y: 1100))
        let shape = place.dropArea.outline(at: .init(1, NotchPlacement.dropDepth))
        #expect(drop.isOpen && glass.look == look && glass.shape == shape && glass.frame.size == drop.panel.frame.size)
        drop.close(animated: false)
        // Reduce Transparency: no glass at all.
        look = nil
        begin(try make("a.txt") as NSURL, CGPoint(x: 900, y: 1100))
        #expect(drop.isOpen && drop.view.glass == nil)
    }

    @Test func theAreaGrowsOutOfTheCameraAndSlidesBack() async throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        let drop = try drop(drag, model)
        defer { drop.close(animated: false) }
        let near = CGPoint(x: 756, y: 900), far = CGPoint(x: 200, y: 300)
        drop.mouseDown()
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: near)
        #expect(drop.view.progress < 0.2)
        // The whole area takes the file at once, also while it still grows.
        #expect(drop.isOpen && !drop.panel.ignoresMouseEvents)
        try await Task.sleep(for: .milliseconds(900))
        #expect(abs(drop.view.progress - 1) < 0.01)
        // Taken away again: it closes without waiting for the button.
        drop.dragged(at: far)
        #expect(!drop.isOpen && drop.panel.ignoresMouseEvents && drop.view.progress > 0.8)
        // Back before it has closed: it turns round where it is.
        try await Task.sleep(for: .milliseconds(100))
        let turning = drop.view.progress
        drop.dragged(at: near)
        #expect(drop.isOpen && turning > 0.05 && abs(drop.view.progress - turning) < 0.25)
        try await Task.sleep(for: .milliseconds(900))
        #expect(drop.isOpen && abs(drop.view.progress - 1) < 0.01)
    }

    @Test func aFileBesideTheAreaGoesToTheWindowBehind() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        let drop = try drop(drag, model)
        defer { drop.close(animated: false) }
        drop.mouseDown()
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        // The window has a clear margin for the spring. The shape is 315 by 98.
        for (point, inside) in [(CGPoint(x: 756, y: 920), true), (CGPoint(x: 756, y: 875), false),
                                (CGPoint(x: 590, y: 920), false), (CGPoint(x: 910, y: 890), true),
                                (CGPoint(x: 756, y: 981), true)] {
            drop.dragged(at: point)
            #expect(drop.isOpen && drop.panel.frame.contains(point))
            #expect(drop.panel.ignoresMouseEvents == !inside, "\(point)")
        }
    }

    @Test func escapeClosesTheAreaForTheRestOfThatDrag() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        let drop = try drop(drag, model)
        defer { drop.close(animated: false) }
        let near = CGPoint(x: 756, y: 900)
        drop.mouseDown()
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: near)
        drop.view.show(.over)
        // Escape. The button is still down, and the pointer moves on.
        drop.view.ended()
        #expect(!drop.isOpen && drop.panel.ignoresMouseEvents)
        drop.dragged(at: near)
        #expect(!drop.isOpen)
        // A new drag of the same file opens it again.
        drop.mouseDown()
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: near)
        #expect(drop.isOpen)
        // The end of a drag that was dropped here leaves "Kept" on screen.
        #expect(drop.view.take(drag))
        drop.view.ended()
        #expect(drop.isOpen && drop.view.stage == .kept(1))
    }

    @Test func aReleasedFileHasTimeToArrive() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        let drag = NSPasteboard.withUniqueName()
        defer { model.stop(); drag.releaseGlobally() }
        var pressed = true
        let place = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                                left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                                right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
        let drop = ShelfDrop(model: model, board: drag, placement: { place }, pressed: { pressed }, orderFront: false, reduceMotion: { false })
        defer { drop.close(animated: false) }
        drag.clearContents()
        drag.writeObjects([try make("a.txt") as NSURL])
        drop.dragged(at: CGPoint(x: 756, y: 900))
        drop.view.show(.over)
        // The button is up, but macOS hasn't handed over the file yet.
        pressed = false
        drop.check()
        #expect(drop.isOpen)
        #expect(drop.view.take(drag) && drop.view.stage == .kept(1) && drop.view.icons.count == 1)
        drop.check()
        #expect(drop.isOpen && drop.panel.ignoresMouseEvents)
        // A drop that never comes doesn't leave the area open.
        drop.view.show(.over)
        for _ in 0..<20 { drop.check() }
        #expect(!drop.isOpen)
    }

    @Test func dragAllCountsOnlyFilesThatAreThere() throws {
        let shelf = FileShelf()
        let urls = try ["a.txt", "b.txt", "c.txt"].map(make)
        shelf.add(urls)
        try FileManager.default.removeItem(at: urls[0])
        shelf.refresh()
        #expect(ShelfView.dragLabel(shelf.files) == "Drag all 2 files")
    }

    @Test func turningTheShelfOffForgetsTheFiles() throws {
        let defaults = try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString))
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        #expect(model.showShelf)
        model.shelf.add([try make("a.txt")])
        model.toggleShelf()
        // Switched off stays off, also after a restart.
        #expect(model.shelf.files.isEmpty && !HubModel(defaults: defaults).showShelf)
        let copied = board([try make("b.txt") as NSURL])
        defer { copied.releaseGlobally() }
        model.keepCopiedFiles(from: copied)
        #expect(model.shelf.files.isEmpty)
        model.toggleShelf()
        model.keepCopiedFiles(from: copied)
        #expect(model.shelf.files.map(\.name) == ["b.txt"])
    }
}

@MainActor struct ShelfViewTests {
    @Test func draggingOutOffersNoMoveAndCarriesRealFiles() throws {
        #expect(!FileDrag.Source.allowed.contains(.move) && !FileDrag.Source.allowed.contains(.generic))
        let url = URL(fileURLWithPath: "/usr/bin/true")
        let items = FileDrag.Source.items([url, url], at: .zero)
        #expect(items.count == 2 && (items[0].item as? NSURL)?.path == url.path)
    }

    /// Set ARRIVE_SHELF_RENDERS to a folder to look at the pictures.
    @Test func panelAndDropAreaFit() throws {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: "/private/tmp/ShelfView-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Shelf-" + UUID().uuidString)))
        defer { model.stop() }
        let urls = try ["Quarterly report with a rather long file name.pdf", "Photo.png", "notes.txt"].map { name in
            let url = folder.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            return url
        }
        model.shelf.add(urls)
        try FileManager.default.removeItem(at: urls[2])
        model.shelf.refresh()
        for dark in [false, true] {
            let panel = ActivityPanel(model: model, limit: CGSize(width: 360, height: 600), close: {}, solid: true, snapshotDate: .now)
            let size = try render(panel.environment(\.colorScheme, dark ? .dark : .light), dark, "panel")
            #expect(size.width == 360 && (200...420).contains(size.height), "\(size)")
        }
        for (name, stage) in [("ready", ShelfDropView.Stage.ready), ("over", .over), ("kept", .kept(3))] {
            _ = try render(ShelfDropLabel(content: .init(stage: stage, icons: [NSWorkspace.shared.icon(forFile: "/bin/ls")])).frame(width: 291, height: 64), true, name)
        }
    }

    private func render(_ view: some View, _ dark: Bool, _ name: String) throws -> CGSize {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        guard let out = ProcessInfo.processInfo.environment["ARRIVE_SHELF_RENDERS"] else { return size }
        let panel = FloatingPanel(shadow: false)
        panel.appearance = host.appearance
        panel.setContentSize(size)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        return size
    }
}
