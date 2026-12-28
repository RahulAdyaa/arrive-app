import ArriveIPC
import Foundation
import ServiceManagement

extension UserDefaults {
    /// A separate profile also has separate settings.
    static var arrive: UserDefaults {
        testSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    fileprivate static var testSuite: String? {
        let env = ProcessInfo.processInfo.environment
        guard env["ARRIVE_HOME"] != nil, let suite = env["ARRIVE_DEFAULTS_SUITE"], suite.hasPrefix("Arrive") else { return nil }
        return suite
    }
}

/// What install.sh --uninstall can't do from outside. No window opens.
enum Uninstall {
    /// Nil if Arrive was started normally.
    static func run(_ arguments: [String], connection: AgentConnection = AgentConnection()) -> Int32? {
        switch arguments.dropFirst().first {
        case "--disconnect-agents": return disconnect(connection)
        case "--erase-settings":
            let domain = UserDefaults.testSuite ?? Bundle.main.bundleIdentifier ?? "local.rahuladyaa.Arrive"
            UserDefaults.arrive.removePersistentDomain(forName: domain)
            return UserDefaults.arrive.synchronize() ? 0 : 1
        default: return nil
        }
    }

    /// Arrive's own part does nothing once Arrive is gone. An edited one is
    /// the person's to check, so say exactly where it is.
    static let statusLineLeft = """
        Claude’s status line was edited after Arrive joined it, so it stays as it is.
        In ~/.claude/settings.json, look at "command" under "statusLine". If it is only Arrive’s \
        (…/Arrive/arrivectl" claude-usage …), delete the whole "statusLine" entry. \
        If your own command is in there too, keep only that.
        """

    /// Looks at every agent, because the list of connected ones may be gone.
    /// Settings without a line of ours aren't written.
    static func disconnect(_ connection: AgentConnection) -> Int32 {
        var failed = false
        for provider in AgentProvider.allCases {
            do {
                if try !connection.disconnect(provider) {
                    print(statusLineLeft)
                }
            } catch {
                failed = true
                print("Couldn’t disconnect \(provider.displayName). \(error.localizedDescription)")
            }
        }
        if UserDefaults.testSuite == nil, SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        return failed ? 1 : 0
    }
}
