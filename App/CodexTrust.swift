import Foundation

/// Whether Codex runs Arrive's hooks. The person decides that in Codex's own
/// settings. Arrive only asks Codex what was decided. It never writes that
/// record and never presses anything there.
struct CodexTrust: Sendable {
    /// Changes whenever Codex may have written a decision.
    var stamp: @Sendable () -> String
    /// Nil if Codex gave no answer.
    var ask: @Sendable () async -> Bool?

    static let real = CodexTrust(stamp: {
        ["config.toml", "hooks.json"].map { name in
            let file = NSHomeDirectory() + "/.codex/" + name
            let facts = try? FileManager.default.attributesOfItem(atPath: file)
            let changed = (facts?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(changed) \(facts?[.size] ?? 0)"
        }.joined(separator: " ")
    }, ask: {
        guard let codex = CodexLimits.program() else { return nil }
        return await read(executable: codex, home: NSHomeDirectory(), timeout: 5)
    })

    static func read(executable: URL, home: String, timeout: TimeInterval) async -> Bool? {
        await CodexLimits.ask(#"{"id":2,"method":"hooks/list","params":{"cwds":["/"]}}"#, executable, home, timeout) { (list: Hooks) in
            list.trusted
        }
    }

    struct Hooks: Decodable, Sendable {
        struct Place: Decodable, Sendable { let hooks: [Hook] }
        struct Hook: Decodable, Sendable {
            let command: String?
            let enabled: Bool?
            let trustStatus: String?
        }
        let data: [Place]

        /// Every one of Arrive's hooks has to run. Other programs' don't count.
        var trusted: Bool? {
            let own = data.flatMap(\.hooks).filter { hook in
                hook.command.map { $0.contains("arrivectl") && $0.contains("agent-hook codex") } == true
            }
            guard !own.isEmpty else { return nil }
            return own.allSatisfy { $0.enabled != false && ["trusted", "managed"].contains($0.trustStatus ?? "") }
        }
    }
}
