import ArriveIPC
import Foundation

/// The requests waiting for a click, oldest first, in memory only. Nothing
/// here decides: `answer` runs from the Allow and Deny buttons alone.
@MainActor
final class AgentAnswers {
    private(set) var pending: [AgentAsk] = []
    /// Reaches the one hook that waits for this ID. False if it's gone.
    var send: (UUID, Bool) -> Bool = { _, _ in false }
    var dismiss: (UUID) -> Void = { _ in }
    var onAnswered: (AgentAsk) -> Void = { _ in }
    var onChange: () -> Void = {}
    private var readyAt: TimeInterval = 0
    private var asked: [UUID: TimeInterval] = [:]
    /// Requests that a card shows from the first to the last character.
    private var whole: Set<UUID> = []
    private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    /// A card that appears or moves under the pointer can't be pressed by
    /// accident. Call this whenever that may have happened.
    func hold() { readyAt = now() + 0.5 }

    func add(_ ask: AgentAsk) {
        guard !pending.contains(where: { $0.id == ask.id }) else { return }
        // Claude asks again once the earlier request is settled. Only calls
        // from the same reply can wait side by side.
        let old = pending.filter { $0.session == ask.session && now() - (asked[$0.id] ?? 0) > 1 }
        old.forEach { remove($0.id); dismiss($0.id) }
        pending.append(ask)
        asked[ask.id] = now()
        changed()
    }

    /// The hook left: stopped, timed out or crashed.
    func end(_ id: UUID) {
        guard pending.contains(where: { $0.id == id }) else { return }
        remove(id)
        changed()
    }

    /// The agent moved on while its hook still waits.
    func withdraw(_ id: UUID) {
        guard pending.contains(where: { $0.id == id }) else { return }
        dismiss(id)
        end(id)
    }

    /// Only the card knows whether all of it can be seen.
    func show(_ id: UUID, whole fits: Bool) {
        if fits, pending.contains(where: { $0.id == id }) { whole.insert(id) } else { whole.remove(id) }
    }

    private func remove(_ id: UUID) {
        pending.removeAll { $0.id == id }
        asked[id] = nil
        whole.remove(id)
    }

    func clear() {
        guard !pending.isEmpty else { return }
        pending.forEach { remove($0.id); dismiss($0.id) }
        changed()
    }

    @discardableResult
    func answer(_ id: UUID, allow: Bool) -> Bool {
        guard now() >= readyAt, whole.contains(id), let ask = pending.first(where: { $0.id == id }) else { return false }
        // Gone before it is sent, so a second click can't find it.
        remove(id)
        let sent = send(id, allow)
        if sent { onAnswered(ask) }
        changed()
        return sent
    }

    private func changed() {
        hold()
        onChange()
    }
}

enum AnswerText {
    /// What a person reads must be what the agent runs. Characters that hide
    /// text, reorder it or pass for a plain space appear as their code.
    static func visible(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if hidden(scalar) { result.append(contentsOf: "⟨U+\(code(scalar))⟩".unicodeScalars) }
            else { result.append(scalar) }
        }
        return String(result)
    }

    private static func code(_ scalar: Unicode.Scalar) -> String {
        let hex = String(scalar.value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, 4 - hex.count)) + hex
    }

    private static func hidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\n", "\t", " ": return false
        // Our own mark, so that nobody else can write one.
        case "\u{27E8}", "\u{27E9}": return true
        // Letters and symbols that draw nothing.
        case "\u{115F}", "\u{1160}", "\u{3164}", "\u{FFA0}", "\u{2800}", "\u{FFFC}": return true
        default: break
        }
        switch scalar.value {
        // Hebrew, Arabic and other letters that swap the order around them.
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
        default: break
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned,
             .lineSeparator, .paragraphSeparator, .spaceSeparator: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
