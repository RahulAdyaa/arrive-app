import Foundation

/// Payloads whose fields aren't named like Claude's. The event already has our
/// name. Return nil for what no row can show.
enum AgentPayload {
    /// A helper is a conversation of its own that names the main one.
    static func antigravity(_ hook: [String: Any]) -> [String: Any]? {
        guard let id = hook["conversationId"] as? String, var event = hook["hook_event_name"] as? String else { return nil }
        let root = (hook["rootConversationId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        let isHelper = root != id
        switch (event, hook["terminationReason"] as? String ?? "") {
        case ("UserPromptSubmit", _):
            // Before every model call. Only the first one follows a prompt.
            let isFirst = hook["invocationNum"] as? Int == 0
            if isHelper && !isFirst { return nil }
            event = isHelper ? "SubagentStart" : isFirst ? event : "Working"
        case ("Stop", _) where isHelper: event = "SubagentStop"
        case ("Stop", "ERROR"): event = "StopFailure"
        case ("Stop", "USER_CANCELED"): event = "Interrupt"
        // Cut off by a limit, not done.
        case ("Stop", let reason) where reason.hasPrefix("MAX_"): event = "Interrupt"
        default: break
        }
        var result: [String: Any] = ["hook_event_name": event, "session_id": root]
        if isHelper { result["agent_id"] = id }
        result["cwd"] = (hook["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (hook["workspacePaths"] as? [String])?.first
        result["prompt"] = hook["lastUserInput"]
        if let call = hook["toolCall"] as? [String: Any] {
            result["tool_name"] = call["name"]
            result["tool_use_id"] = call["id"]
        }
        return result
    }

    private static let helperEvents: Set<String> = [
        "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "PermissionDenied", "Notification"]

    /// For agents that don't say reliably when a helper ends. Its work counts
    /// for the main conversation. Its own beginning and end are left out.
    static func flat(_ hook: [String: Any]) -> [String: Any]? {
        guard let agent = hook["agent_id"] as? String, !agent.isEmpty else { return hook }
        var result = hook
        result["agent_id"] = nil
        if agent == "main" { return result }
        // A helper counts its own turns.
        result["turn_id"] = nil
        // It also has a list of its own.
        if let tool = hook["tool_name"] as? String, AgentProgress.lists.contains(tool) { result["tool_input"] = nil }
        return helperEvents.contains(hook["hook_event_name"] as? String ?? "") ? result : nil
    }

    /// PermissionRequest already said it, and with the tool.
    static func withoutRepeatedRequest(_ hook: [String: Any]) -> [String: Any]? {
        hook["hook_event_name"] as? String == "Notification" && hook["notification_type"] as? String == "permission_prompt" ? nil : hook
    }

    static func qoder(_ hook: [String: Any]) -> [String: Any]? {
        guard var result = withoutRepeatedRequest(hook).flatMap(flat) else { return nil }
        if result["hook_event_name"] as? String == "Interrupt" {
            switch result["reason"] as? String {
            // Stop says this one.
            case "end_turn", nil: return nil
            case "error": result["hook_event_name"] = "StopFailure"
            default: break
            }
        }
        return result
    }

    static func gemini(_ hook: [String: Any]) -> [String: Any]? {
        var result = hook
        if hook["notification_type"] as? String == "ToolPermission" { result["notification_type"] = "permission_prompt" }
        return result
    }

    static func copilot(_ hook: [String: Any]) -> [String: Any]? {
        var result = hook
        switch hook["hook_event_name"] as? String {
        case "Notification":
            guard ["permission_prompt", "elicitation_dialog"].contains(hook["notification_type"] as? String ?? "") else { return nil }
            // Only this event has the other spelling.
            result["session_id"] = hook["session_id"] ?? hook["sessionId"]
        case "StopFailure":
            guard hook["recoverable"] as? Bool == false else { return nil }
        default: break
        }
        return flat(result)
    }

    static func kimi(_ hook: [String: Any]) -> [String: Any]? {
        var result = hook
        result["tool_use_id"] = hook["tool_call_id"]
        if let parts = hook["prompt"] as? [[String: Any]] { result["prompt"] = parts.lazy.compactMap { $0["text"] as? String }.first }
        return flat(result)
    }

    static func cursor(_ hook: [String: Any]) -> [String: Any]? {
        var result = hook
        result["session_id"] = hook["conversation_id"]
        // Changes with every message somebody sends.
        result["turn_id"] = hook["generation_id"]
        result["cwd"] = (hook["workspace_roots"] as? [String])?.first
        if hook["hook_event_name"] as? String == "Stop" {
            switch hook["status"] as? String {
            case "aborted": result["hook_event_name"] = "Interrupt"
            case "error": result["hook_event_name"] = "StopFailure"
            default: break
            }
        }
        return result
    }
}
