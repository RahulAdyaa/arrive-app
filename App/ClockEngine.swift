import AppKit
import ArriveIPC
import HubCore

enum ClockDelivery: Equatable {
    case normal, wake, missed
}

struct ClockItem: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case timer, alarm }

    let id: String
    let kind: Kind
    let title: String
    let start: Date
    fileprivate(set) var end: Date
    fileprivate let hour: Int?
    fileprivate let minute: Int?
    fileprivate var zone: String?

    var key: ActivityKey { ActivityKey(source: "arrive." + kind.rawValue, id: id) }

    fileprivate func snapshot(seq: Int, at date: Date, state: ActivityState) -> HubCore.Activity {
        let progress = kind == .timer
            ? min(1, max(0, date.timeIntervalSince(start) / end.timeIntervalSince(start))) : nil
        return HubCore.Activity(source: key.source, id: id, seq: seq, title: title, state: state,
                                progress: progress, eta: state == .running ? end : nil,
                                startedAt: start, updatedAt: max(date, start))
    }
}

enum ClockError: LocalizedError {
    case limit, invalidTime, invalidLabel, invalidFile

    var errorDescription: String? {
        switch self {
        case .limit: return "You can have up to five timers and alarms."
        case .invalidTime: return "Choose a valid timer duration or alarm time."
        case .invalidLabel: return "Use one line of up to 40 characters."
        case .invalidFile: return "Arrive couldn’t read the saved timers and alarms."
        }
    }
}

/// One wall-clock deadline for all pending items. The heartbeat only keeps
/// HubCore records live. Time remaining never depends on counting callbacks.
@MainActor
final class ClockEngine: NSObject {
    static let limit = 5
    private let file: PrivateStateFile?
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let automatic: Bool
    private var deadline: Timer?
    private var heartbeat: Timer?
    private var activity: NSObjectProtocol?
    private var sequence = 0
    private var sleeping = false
    private var restored = false

    private(set) var pending: [ClockItem] = []
    var onSnapshot: ((ClockItem, HubCore.Activity, ClockDelivery) -> Void)?
    var onError: ((Error) -> Void)?

    init(paths: HubPaths?, now: @escaping () -> Date = Date.init,
         calendar: @escaping () -> Calendar = { .current }, automatic: Bool = true) {
        file = paths.map { PrivateStateFile(directory: $0.directory, kind: .clocks) }
        self.now = now
        self.calendar = calendar
        self.automatic = automatic
        super.init()
        guard automatic else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(timeZoneChanged),
                                               name: .NSSystemTimeZoneDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(tick),
                                               name: .NSSystemClockDidChange, object: nil)
    }

    func restore() throws {
        guard !restored else { return }
        let date = now()
        do {
            guard let data = try file?.read(limit: 16_384) else { restored = true; return }
            pending = try decode(data, at: date)
        } catch is DecodingError, is EncodingError, ClockError.invalidFile,
                WireError.invalidActivity, PrivateStateFile.ReadError.exceedsLimit {
            // Recover only damaged contents. Unsafe paths and failed reads or
            // removals must still block insertion until storage is safe again.
            try file?.clear()
            restored = true
            onError?(ClockError.invalidFile)
            return
        }
        restored = true
        refresh(at: date, delivery: .missed)
    }

    private func decode(_ data: Data, at date: Date) throws -> [ClockItem] {
        let saved = try JSONDecoder().decode([ClockItem].self, from: data)
        guard saved.count <= Self.limit, Set(saved.map(\.id)).count == saved.count else {
            throw ClockError.invalidFile
        }
        for item in saved {
            guard item.title.count <= 40, !item.title.isEmpty,
                  item.kind == .timer ? item.end > item.start :
                      (0..<24).contains(item.hour ?? -1) && (0..<60).contains(item.minute ?? -1)
            else { throw ClockError.invalidFile }
            // Apply the same ID, timestamp and label checks as HubCore.
            _ = try JSONEncoder().encode(item.snapshot(seq: 1, at: date, state: .running))
        }
        return saved
    }

    @discardableResult
    func timer(seconds: Int, label: String = "") throws -> ClockItem {
        let date = now()
        let end = date.addingTimeInterval(TimeInterval(seconds))
        guard seconds > 0, end < Date.distantFuture else { throw ClockError.invalidTime }
        let duration = seconds.isMultiple(of: 60) ? "\(seconds / 60) min" : "\(seconds) sec"
        return try insert(ClockItem(id: UUID().uuidString.lowercased(), kind: .timer,
                                    title: title(label, fallback: duration + " timer"),
                                    start: date, end: end, hour: nil, minute: nil, zone: nil))
    }

    @discardableResult
    func alarm(hour: Int, minute: Int, label: String = "") throws -> ClockItem {
        let date = now(), cal = calendar()
        guard let end = nextAlarm(in: cal, after: date, hour: hour, minute: minute) else {
            throw ClockError.invalidTime
        }
        return try insert(ClockItem(id: UUID().uuidString.lowercased(), kind: .alarm,
                                    title: title(label, fallback: "Alarm"),
                                    start: date, end: end, hour: hour, minute: minute,
                                    zone: cal.timeZone.identifier))
    }

    private func nextAlarm(in calendar: Calendar, after date: Date, hour: Int, minute: Int) -> Date? {
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute, second: 0),
                                 matchingPolicy: .strict)
    }

    private func title(_ label: String, fallback: String) throws -> String {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard trimmed.count <= 40, trimmed.unicodeScalars.count <= 128,
              trimmed.rangeOfCharacter(from: .newlines) == nil,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw ClockError.invalidLabel }
        return trimmed.isEmpty ? fallback : trimmed
    }

    private func insert(_ item: ClockItem) throws -> ClockItem {
        if !restored { try restore() }
        guard pending.count < Self.limit else { throw ClockError.limit }
        let next = (pending + [item]).sorted { $0.end < $1.end }
        try save(next)
        pending = next
        schedule()
        emit(item, state: .running, at: item.start)
        return item
    }

    func cancel(id: String) throws {
        guard let item = pending.first(where: { $0.id == id }) else { return }
        let next = pending.filter { $0.id != id }
        try save(next)
        pending = next
        schedule()
        emit(item, state: .cancelled, at: now())
    }

    private func save(_ items: [ClockItem]) throws {
        if items.isEmpty { try file?.clear() }
        else { try file?.write(JSONEncoder().encode(items)) }
    }

    private func emit(_ item: ClockItem, state: ActivityState, at date: Date,
                      delivery: ClockDelivery = .normal) {
        sequence += 1
        onSnapshot?(item, item.snapshot(seq: sequence, at: date, state: state), delivery)
    }

    @objc func willSleep() {
        sleeping = true
        schedule()
    }

    @objc func didWake() {
        sleeping = false
        refresh(at: now(), delivery: .wake)
    }

    @objc func timeZoneChanged() { tick() }

    @objc func tick() {
        guard !sleeping else { return }
        refresh(at: now(), delivery: .normal)
    }

    private func refresh(at date: Date, delivery: ClockDelivery) {
        guard !pending.isEmpty else { return }
        let old = pending
        let due = old.filter { $0.end <= date }
        pending.removeAll { $0.end <= date }
        let cal = calendar()
        for i in pending.indices where pending[i].kind == .alarm && pending[i].zone != cal.timeZone.identifier {
            guard let hour = pending[i].hour, let minute = pending[i].minute,
                  let end = nextAlarm(in: cal, after: date, hour: hour, minute: minute) else { continue }
            pending[i].end = end
            pending[i].zone = cal.timeZone.identifier
        }
        pending.sort { $0.end < $1.end }
        if pending != old {
            // A storage failure must never suppress a due alarm or replay it
            // on every tick. An expired disk entry is silent on next launch.
            do { try save(pending) } catch { onError?(error) }
        }
        schedule()
        for item in due {
            emit(item, state: delivery == .missed ? .cancelled : .succeeded, at: date, delivery: delivery)
        }
        for item in pending { emit(item, state: .running, at: date) }
    }

    private func schedule() {
        guard automatic else { return }
        deadline?.invalidate()
        deadline = nil
        guard !sleeping, let next = pending.first else {
            disarm()
            return
        }
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                            reason: "Deliver Arrive timers and alarms on time")
        }
        if heartbeat == nil {
            let timer = Timer(timeInterval: 8, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = 0.25
            heartbeat = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        let timer = Timer(fire: next.end, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        deadline = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func disarm() {
        deadline?.invalidate()
        deadline = nil
        heartbeat?.invalidate()
        heartbeat = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    func stop() {
        disarm()
        if automatic {
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            NotificationCenter.default.removeObserver(self)
        }
    }
}
