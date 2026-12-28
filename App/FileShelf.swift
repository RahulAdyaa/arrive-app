import AppKit

/// Files kept at hand until Arrive quits. Only references: the files stay
/// where they are, and the list is never written down.
@MainActor
final class FileShelf {
    static let limit = 20

    struct File: Identifiable, Equatable {
        let id = UUID()
        fileprivate(set) var url: URL
        fileprivate(set) var missing = false
        /// Finds the file again after a rename or a move.
        fileprivate let bookmark: Data?
        var name: String { url.lastPathComponent }
    }

    private(set) var files = [File]()
    var onChange: (() -> Void)?

    @discardableResult func add(_ urls: [URL]) -> Int {
        var fresh = [File]()
        for url in urls where url.isFileURL && fresh.count < Self.limit {
            guard Self.exists(url), !fresh.contains(where: { $0.url.path == url.path }) else { continue }
            fresh.append(files.first { $0.url.path == url.path && !$0.missing }
                ?? File(url: url, bookmark: try? url.bookmarkData(options: .minimalBookmark)))
        }
        guard !fresh.isEmpty else { return 0 }
        let kept = Set(fresh.map(\.url.path))
        files = Array((fresh + files.filter { !kept.contains($0.url.path) }).prefix(Self.limit))
        onChange?()
        return fresh.count
    }

    func remove(_ id: UUID) {
        files.removeAll { $0.id == id }
        onChange?()
    }

    func clear() {
        guard !files.isEmpty else { return }
        files.removeAll()
        onChange?()
    }

    /// Looks only when the list is about to be seen or dragged.
    func refresh() {
        let old = files
        for i in files.indices {
            if Self.exists(files[i].url) { files[i].missing = false; continue }
            var stale = false
            if let data = files[i].bookmark,
               let found = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                    relativeTo: nil, bookmarkDataIsStale: &stale),
               Self.exists(found), !found.pathComponents.contains(".Trash") {
                files[i].url = found
                files[i].missing = false
            } else {
                files[i].missing = true
            }
        }
        if files != old { onChange?() }
    }

    func draggable(_ chosen: [File]) -> [URL] {
        refresh()
        let ids = Set(chosen.map(\.id))
        return files.filter { ids.contains($0.id) && !$0.missing }.map(\.url)
    }

    /// Reads the clipboard's contents, so only after a drop or a click.
    static func urls(on board: NSPasteboard) -> [URL] {
        board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}
