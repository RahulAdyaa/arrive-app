import Foundation

/// One pointer timer and one event timer. The presenter signals the end of
/// each spring so a hold never starts before its content is fully visible.
@MainActor
final class NotchHover {
    enum State: Equatable {
        case compact, peek, stretch(NotchEvent)
    }

    private(set) var state: State = .compact {
        didSet { if state != oldValue { onChange?() } }
    }
    var event: NotchEvent? {
        if case .stretch(let event) = state { return event }
        return nil
    }
    var onChange: (() -> Void)?
    var onIntent: ((Bool) -> Void)?
    var onPrepare: ((NotchEvent) -> Void)?
    var canPresent: (NotchEvent) -> Bool = { _ in true }
    var hasIntent: Bool { pointerTask != nil || warming != nil }
    var busy: Bool { state != .compact || hasIntent || closing || !queue.isEmpty }
    private(set) var queue: [NotchEvent] = []
    private var deferredAgent: NotchEvent?
    private var inside = false
    private var overPill = false
    private var closing = false
    private var pointerTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var warming: NotchEvent? {
        didSet { if let warming { onPrepare?(warming) } }
    }
    private var remaining: Duration?
    private var deadline: ContinuousClock.Instant?
    private let speed: Double

    init(speed: Double = 1) { self.speed = speed }

    deinit {
        pointerTask?.cancel()
        eventTask?.cancel()
    }

    func pointer(inside: Bool, reversing: Bool = false, overPill: Bool = false) {
        guard event?.kind != .ring else { return }
        guard inside != self.inside || overPill != self.overPill else { return }
        self.overPill = overPill
        self.inside = inside
        cancelPointer()
        if inside {
            guard state != .peek else { return }
            if let deadline {
                remaining = max(.zero, deadline - .now)
                self.deadline = nil
                eventTask?.cancel()
            }
            // A click target must not turn into a different row under
            // the pointer. Resume normal dwell once the pill is left.
            if overPill { return }
            if reversing && state == .compact {
                openRows()
            } else {
                dwell(.milliseconds(100)) { $0.openRows() }
            }
        } else if state == .peek {
            if reversing { close() }
            else { dwell(.milliseconds(250)) { $0.close() } }
        } else {
            resumeHold()
            beginNext()
        }
    }

    private func openRows() {
        guard event?.kind != .ring else { return }
        // A deliberate hover takes over the current message. Preserve the
        // remaining events for when the user leaves the rows.
        if let warming { queue.insert(warming, at: 0); trimQueue() }
        clearEventTimer()
        closing = false
        state = .peek
    }

    /// An alarm keeps its Stop target. Everyone else yields to a real wait.
    /// Refresh the count in place without restarting the five-second hold.
    func updateAttention(_ next: NotchEvent?, announce: Bool = false) {
        if event?.kind == .ring {
            if announce || deferredAgent != nil { deferredAgent = next }
            return
        }
        if event?.kind == .agent && !announce {
            if let next { state = .stretch(next) }
            else {
                cancelPointer()
                clearEventTimer()
                inside = false
                overPill = false
                close()
            }
            return
        }
        guard announce, let next else { return }
        if let pending = warming ?? event, pending.kind != .agent {
            queue.insert(pending, at: 0)
            trimQueue()
        }
        cancelPointer()
        clearEventTimer()
        inside = false
        overPill = false
        closing = false
        if event != nil {
            // Switching messages in an already open stretch has no new spring.
            remaining = .seconds(5 / speed)
            resumeHold()
        }
        state = .stretch(next)
    }

    /// Only the item currently making sound owns the Stop button. The model
    /// sequences simultaneous rings independently of the three job slots.
    func setRing(_ ring: ClockRing?) {
        let next = ring.map(NotchEvent.init(ring:))
        guard next != nil || event?.kind == .ring, next != event else { return }
        cancelPointer()
        inside = false
        overPill = false
        if let pending = warming ?? event, pending.kind != .ring {
            if pending.kind == .agent { deferredAgent = pending }
            else { queue.insert(pending, at: 0); trimQueue() }
        }
        clearEventTimer()
        if let next {
            closing = false
            state = .stretch(next)
        } else if let agent = deferredAgent {
            deferredAgent = nil
            state = .compact
            updateAttention(agent, announce: true)
        } else {
            // Let the Stop target collapse before a queued alert can become
            // clickable. motionFinished starts the next warmup.
            close()
        }
    }

    func enqueue(_ event: NotchEvent) {
        // A burst of progress updates has one pending slot per job. Only
        // unseen snapshots can be superseded. Leave a visible hold alone.
        func supersedes(_ pending: NotchEvent) -> Bool {
            switch pending.kind {
            case .running:
                return pending.key != nil && pending.key == event.key
            case .group:
                return event.kind == .group || event.kind == .ready || event.kind == .stopped
            default:
                return false
            }
        }
        queue.removeAll { supersedes($0) }
        if let warming, supersedes(warming) {
            self.warming = event
            return
        }
        if let warming, event.important && !warming.important {
            // The first frame hasn't shown yet. Reuse the existing warmup
            // deadline and keep the displaced event first among routine work.
            queue.insert(warming, at: 0)
            self.warming = event
        } else if event.important, let firstRoutine = queue.firstIndex(where: { !$0.important }) {
            queue.insert(event, at: firstRoutine)
        } else {
            queue.append(event)
        }
        trimQueue()
        beginNext()
    }

    private func trimQueue() {
        guard queue.count > 3 else { return }
        if let victim = queue.firstIndex(where: { !$0.important })
            ?? queue.firstIndex(where: { $0.kind == .ready })
            ?? queue.firstIndex(where: { $0.kind == .stopped }) {
            queue.remove(at: victim)
            return
        }

        // Four failures and only three slots. Preserve the oldest two and
        // count the rest in one stretch. Each log stays in the details list.
        let last = queue.removeLast()
        let previous = queue.removeLast()
        let count = previous.failureCount + last.failureCount
        queue.append(NotchEvent(kind: .failed, title: "\(count) jobs failed",
                                subtitle: "Open Arrive for details", failureCount: count))
    }

    private func beginNext() {
        guard state == .compact, !inside, !closing, warming == nil, !queue.isEmpty else { return }
        warming = queue.removeFirst()
        onIntent?(true)
        eventTask = after(.milliseconds(100)) { hover in
            guard let pending = hover.warming else { return }
            hover.warming = nil
            hover.eventTask = nil
            if let next = hover.nextEvent(startingWith: pending) {
                hover.state = .stretch(next)
            } else if !hover.hasIntent {
                hover.onIntent?(false)
            }
        }
    }

    // Cancellation and loss do not always send a terminal event. Validate
    // after warmup and at each handoff, even between model publications.
    private func nextEvent(startingWith pending: NotchEvent? = nil) -> NotchEvent? {
        // Invalid progress may now follow a failure in the priority order.
        // Release those slots before the next burst of updates.
        queue.removeAll { !canPresent($0) }
        if let pending, canPresent(pending) { return pending }
        return queue.isEmpty ? nil : queue.removeFirst()
    }

    func motionFinished() {
        closing = false
        if let hold = event?.hold, remaining == nil {
            remaining = .seconds(hold / speed)
            resumeHold()
        } else {
            beginNext()
        }
    }

    private func resumeHold() {
        guard !inside, let remaining, deadline == nil else { return }
        deadline = .now.advanced(by: remaining)
        eventTask = after(remaining) { $0.advance() }
    }

    func advance() {
        guard event != nil, event?.kind != .ring, !inside else { return }
        clearEventTimer()
        guard let next = nextEvent() else { close(); return }
        state = .stretch(next)
        guard let hold = next.hold else { return }
        remaining = .seconds((hold + 0.2) / speed)
        resumeHold()
    }

    private func close() {
        closing = true
        state = .compact
    }

    #if DEBUG
    func setPreviewOpen(_ open: Bool) {
        cancelPointer()
        inside = open
        if open { openRows() } else { close() }
    }
    #endif

    func reset() {
        cancelPointer()
        clearEventTimer()
        queue.removeAll()
        deferredAgent = nil
        closing = false
        inside = false
        overPill = false
        state = .compact
    }

    private func clearEventTimer() {
        eventTask?.cancel()
        eventTask = nil
        remaining = nil
        deadline = nil
        warming = nil
    }

    private func cancelPointer() {
        guard let pointerTask else { return }
        pointerTask.cancel()
        self.pointerTask = nil
        if !hasIntent { onIntent?(false) }
    }

    private func dwell(_ delay: Duration, _ action: @escaping @MainActor (NotchHover) -> Void) {
        pointerTask = after(delay) { hover in
            hover.pointerTask = nil
            action(hover)
        }
        onIntent?(true)
    }

    private func after(_ delay: Duration, _ action: @escaping @MainActor (NotchHover) -> Void) -> Task<Void, Never> {
        let end = ContinuousClock.now.advanced(by: delay)
        return Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            action(self)
        }
    }
}
