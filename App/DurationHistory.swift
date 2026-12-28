import ArriveIPC
import Foundation
import os

/// Oldest update first, both for the list of projects and for each sample
/// window. Looking up a prediction never changes eviction order.
@MainActor
final class DurationHistory {
    private let file: DurationFile
    private var entries: [DurationEntry]
    private let writer = DispatchQueue(label: "arrive.duration.save", qos: .utility)
    private struct Snapshot: Sendable {
        let entries: [DurationEntry]
        let revision: UInt64
    }
    private let pending = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)
    private var revision: UInt64 = 0
    var onSaveError: (() -> Void)?

    init(paths: HubPaths) {
        file = DurationFile(directory: paths.directory)
        entries = (try? file.load()) ?? []
    }

    var isEmpty: Bool { entries.isEmpty }

    func usualDuration(for digest: String) -> TimeInterval? {
        guard let values = entries.first(where: { $0.digest == digest })?.seconds,
              values.count >= 3 else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }

    func record(success duration: TimeInterval, for digest: String) {
        guard DurationEntry.valid(key: digest), DurationEntry.valid(duration) else { return }
        var entry = DurationEntry(digest: digest, seconds: [])
        if let i = entries.firstIndex(where: { $0.digest == digest }) {
            entry = entries.remove(at: i)
        } else if entries.count == DurationEntry.keyLimit {
            entries.removeFirst()
        }
        if entry.seconds.count == DurationEntry.sampleLimit { entry.seconds.removeFirst() }
        entry.seconds.append(duration)
        entries.append(entry)
        save()
    }

    // Bursts of completions share one pending snapshot behind the in-flight
    // write. No encoding or file I/O in the activity or rendering path.
    private func save() {
        revision &+= 1
        let snapshot = Snapshot(entries: entries, revision: revision)
        let schedule = pending.withLock { slot in
            let needed = slot == nil
            slot = snapshot
            return needed
        }
        guard schedule else { return }
        writer.async { [pending, file, weak self] in
            let next = pending.withLock { slot in
                defer { slot = nil }
                return slot
            }
            guard let next else { return }
            do {
                try file.save(next.entries)
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.revision == next.revision else { return }
                    self.onSaveError?()
                }
            }
        }
    }

    /// Returns something, because Swift would otherwise build the length of
    /// this file's path into the app, and each folder would give another app.
    func flush() { _ = writer.sync { true } }

    func clear() throws {
        // Serialize deletion behind every earlier save, including one already
        // in progress. Only report success once the file is gone.
        try writer.sync { try file.clear() }
        revision &+= 1
        entries.removeAll()
    }
}

private struct DurationEntry: Codable, Sendable {
    static let keyLimit = 500
    static let sampleLimit = 10
    let digest: String
    var seconds: [TimeInterval]

    static func valid(key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func valid(_ value: TimeInterval) -> Bool {
        value > 0 && value < Double(Int.max)
    }
}

private struct DurationFile: Sendable {
    let directory: URL
    private var file: PrivateStateFile { PrivateStateFile(directory: directory, kind: .durations) }

    func load() throws -> [DurationEntry] {
        guard let data = try file.read(limit: 256 * 1024) else { return [] }
        let entries = try JSONDecoder().decode([DurationEntry].self, from: data)
        guard entries.count <= DurationEntry.keyLimit else { return [] }
        var seen = Set<String>()
        for entry in entries {
            guard DurationEntry.valid(key: entry.digest), seen.insert(entry.digest).inserted,
                  (1...DurationEntry.sampleLimit).contains(entry.seconds.count),
                  entry.seconds.allSatisfy(DurationEntry.valid) else { return [] }
        }
        return entries
    }

    func save(_ entries: [DurationEntry]) throws {
        try file.write(JSONEncoder().encode(entries))
    }

    func clear() throws { try file.clear() }
}
